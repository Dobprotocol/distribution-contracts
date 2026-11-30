// SPDX-License-Identifier: BSL-1.0
pragma solidity >=0.8.0 <0.9.0;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";

/// The slice of DistributionPoolV2 the converter talks to.
interface IConverterPool {
    function getParticipationToken() external view returns (address);

    function claimBatch(
        address _shareholder,
        address _token,
        uint256[] calldata _roundIds
    ) external returns (uint256 totalClaimed);
}

/// Same shape as conductors-contracts' KycRegistry.
interface IConverterKyc {
    function isApproved(address account) external view returns (bool);
}

interface IBurnableToken {
    function burn(uint256 amount) external;
}

/**
 * @title ExternalTokenConverter — a one-way entry from a token that already exists into a pool
 *
 * A project that already has a token somewhere else (a Virtuals agent token, a Uniswap-listed
 * ERC20) opens a route into its DobProtocol pool: holders hand in the external token and receive
 * the pool's participation token (B) at a fixed ratio, in whole lots:
 *
 *     lots   = externalAmount / lotSize          (what does not fill a lot stays with the holder)
 *     B out  = lots * bPerLot
 *
 * The external token is retired on the way in — `burn`ed when the token supports it, otherwise
 * sent to 0x…dEaD — so the crossing is irreversible and visible in the external token's supply.
 *
 * ─── Guarantees ─────────────────────────────────────────────────────────────────────────────
 *
 * No owner, no proxy, no setter: every parameter is immutable. The creator has exactly two calls,
 * and both stop at activation:
 *
 *   - {recoverB}: take back the deposited B while the route has not opened;
 *   - {activate}: fix `totalB`, the B the route may ever hand out, and open it.
 *
 * After activation the complete list of ways value leaves is:
 *
 *   1. B → a converter, exactly `lots * bPerLot`, never past `totalB` ({convert});
 *   2. any non-B, non-external token (and native coin) → `beneficiary` ({claimAndForward}).
 *
 * Invariant: `bConverted <= totalB <= B deposited`. B sent here after activation is stuck (it
 * still earns distributions, which go to the beneficiary); there is no rescue, on purpose.
 *
 * ─── Income on unconverted B ────────────────────────────────────────────────────────────────
 *
 * The B waiting here is a shareholder of the pool like any other: each DistributionPoolV2 round
 * snapshots it and owes it its pro-rata share. V2 claims are permissionless and always pay the
 * shareholder, so {claimAndForward} claims for this contract and pushes whatever it holds of that
 * token to `beneficiary`. Rounds expire (365 days by default) and the pool admin can then reclaim
 * what was not claimed, so someone — the beneficiary's keeper — has to call it within that window.
 */
contract ExternalTokenConverter is ReentrancyGuard {
    using SafeERC20 for IERC20;

    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    struct Params {
        address externalToken; // token handed in
        address bToken;        // the pool's participation token
        address pool;          // DistributionPoolV2 whose participation token is `bToken`
        uint256 lotSize;       // external units per lot (raw, with decimals)
        uint256 bPerLot;       // B units per lot (raw)
        bool burnOnConvert;    // true: call burn(); false: send to DEAD
        address kyc;           // isApproved(address) gate; address(0) = ungated
        uint64 startTime;      // absolute earliest open time; 0 = none
        uint64 graceSeconds;   // the route opens this long after activation
        address beneficiary;   // receives the distributions earned by unconverted B; address(0) = creator
        address creator;       // deposits B; may recover it before activation
    }

    IERC20 public immutable externalToken;
    IERC20 public immutable bToken;
    IConverterPool public immutable pool;
    uint256 public immutable lotSize;
    uint256 public immutable bPerLot;
    bool public immutable burnOnConvert;
    IConverterKyc public immutable kyc;
    uint64 public immutable startTime;
    uint64 public immutable graceSeconds;
    address public immutable beneficiary;
    address public immutable creator;

    bool public activated;
    uint64 public opensAt;
    uint256 public totalB;        // B the route may ever hand out, fixed at activation
    uint256 public bConverted;    // B handed out so far
    uint256 public externalIn;    // external units retired so far

    error ZeroAddress();
    error ZeroAmount();
    error SameToken();
    error PoolTokenMismatch();
    error NotCreator();
    error AlreadyActivated();
    error NotActivated();
    error NotOpen();
    error BNotHere();
    error NotWholeLots();
    error ExceedsAvailable();
    error KycRequired();
    error UnexpectedTransferAmount();
    error BurnFailed();
    error NotForwardable();
    error NothingToForward();
    error NativeTransferFailed();

    event Activated(uint256 totalB, uint64 opensAt);
    event BRecovered(address indexed creator, uint256 amount);
    event Converted(address indexed account, uint256 lots, uint256 externalAmount, uint256 bOut);
    event Forwarded(address indexed token, address indexed beneficiary, uint256 amount);

    constructor(Params memory p) {
        if (
            p.externalToken == address(0) ||
            p.bToken == address(0) ||
            p.pool == address(0) ||
            p.creator == address(0)
        ) revert ZeroAddress();
        // Like unassigned shares in a DobProtocol pool, the income of B nobody has converted
        // yet belongs to whoever put that B here unless another wallet is named.
        if (p.beneficiary == address(0)) p.beneficiary = p.creator;
        if (p.externalToken == p.bToken) revert SameToken();
        if (p.lotSize == 0 || p.bPerLot == 0) revert ZeroAmount();
        // The B handed out must be the pool's own participation token, or the income
        // forwarding (and the route itself) would point at the wrong pool.
        if (IConverterPool(p.pool).getParticipationToken() != p.bToken) revert PoolTokenMismatch();

        externalToken = IERC20(p.externalToken);
        bToken = IERC20(p.bToken);
        pool = IConverterPool(p.pool);
        lotSize = p.lotSize;
        bPerLot = p.bPerLot;
        burnOnConvert = p.burnOnConvert;
        kyc = IConverterKyc(p.kyc);
        startTime = p.startTime;
        graceSeconds = p.graceSeconds;
        beneficiary = p.beneficiary;
        creator = p.creator;
    }

    /// Native coin from native-currency distribution rounds; forwarded by {claimAndForward}.
    receive() external payable {}

    // ─── Creator, before activation ────────────────────────────────────────────

    /**
     * @notice Open the route with `_totalB` of the B held here. Creator only, once.
     *         The amount is stated rather than read so a dust donation cannot break the
     *         whole-lot check; it must be a multiple of `bPerLot` so no B is left unreachable.
     */
    function activate(uint256 _totalB) external {
        if (msg.sender != creator) revert NotCreator();
        if (activated) revert AlreadyActivated();
        if (_totalB == 0) revert ZeroAmount();
        if (_totalB % bPerLot != 0) revert NotWholeLots();
        if (bToken.balanceOf(address(this)) < _totalB) revert BNotHere();

        activated = true;
        totalB = _totalB;
        uint64 afterGrace = uint64(block.timestamp) + graceSeconds;
        opensAt = startTime > afterGrace ? startTime : afterGrace;
        emit Activated(_totalB, opensAt);
    }

    /// @notice Send all B held here back to the creator. Before activation only.
    function recoverB() external nonReentrant returns (uint256 amount) {
        if (msg.sender != creator) revert NotCreator();
        if (activated) revert AlreadyActivated();
        amount = bToken.balanceOf(address(this));
        if (amount == 0) revert ZeroAmount();
        bToken.safeTransfer(creator, amount);
        emit BRecovered(creator, amount);
    }

    // ─── The route ─────────────────────────────────────────────────────────────

    /**
     * @notice Hand in `lots * lotSize` of the external token (approve it first) and receive
     *         `lots * bPerLot` B. The external token is burned or sent to DEAD in the same call.
     */
    function convert(uint256 lots) external nonReentrant returns (uint256 bOut) {
        if (!activated) revert NotActivated();
        if (block.timestamp < opensAt) revert NotOpen();
        if (lots == 0) revert ZeroAmount();
        if (address(kyc) != address(0) && !kyc.isApproved(msg.sender)) revert KycRequired();
        bOut = lots * bPerLot;
        if (bOut > totalB - bConverted) revert ExceedsAvailable();
        uint256 amount = lots * lotSize;

        bConverted += bOut;
        externalIn += amount;

        if (burnOnConvert) {
            uint256 before = externalToken.balanceOf(address(this));
            uint256 supplyBefore = externalToken.totalSupply();
            externalToken.safeTransferFrom(msg.sender, address(this), amount);
            // A fee-on-transfer token would credit less than the lots paid for.
            if (externalToken.balanceOf(address(this)) - before != amount) revert UnexpectedTransferAmount();
            IBurnableToken(address(externalToken)).burn(amount);
            if (
                externalToken.balanceOf(address(this)) != before ||
                externalToken.totalSupply() != supplyBefore - amount
            ) revert BurnFailed();
        } else {
            uint256 before = externalToken.balanceOf(DEAD);
            externalToken.safeTransferFrom(msg.sender, DEAD, amount);
            if (externalToken.balanceOf(DEAD) - before != amount) revert UnexpectedTransferAmount();
        }

        bToken.safeTransfer(msg.sender, bOut);
        emit Converted(msg.sender, lots, amount, bOut);
    }

    // ─── Income on unconverted B ───────────────────────────────────────────────

    /**
     * @notice Claim this contract's share of `roundIds` for `token` from the pool (skipping
     *         rounds that are not claimable) and forward everything held of `token` to the
     *         beneficiary. Permissionless: the money can only go to `beneficiary`.
     *         `token == address(0)` is the native coin. Pass an empty `roundIds` to forward only.
     * @return amount forwarded
     */
    function claimAndForward(
        address token,
        uint256[] calldata roundIds
    ) external nonReentrant returns (uint256 amount) {
        if (token == address(bToken) || token == address(externalToken)) revert NotForwardable();
        if (roundIds.length > 0) {
            // claimBatch reverts when nothing in the batch was claimable; that must not
            // block forwarding a balance that is already here.
            try pool.claimBatch(address(this), token, roundIds) returns (uint256) {} catch {}
        }
        if (token == address(0)) {
            amount = address(this).balance;
            if (amount == 0) revert NothingToForward();
            (bool ok, ) = payable(beneficiary).call{value: amount}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            amount = IERC20(token).balanceOf(address(this));
            if (amount == 0) revert NothingToForward();
            IERC20(token).safeTransfer(beneficiary, amount);
        }
        emit Forwarded(token, beneficiary, amount);
    }

    // ─── Views ─────────────────────────────────────────────────────────────────

    /// B still available to converters (0 before activation).
    function bAvailable() public view returns (uint256) {
        return totalB - bConverted;
    }

    /// Whole lots the route can still take.
    function lotsAvailable() external view returns (uint256) {
        return bAvailable() / bPerLot;
    }

    /// How `externalAmount` would convert: whole lots, B out, and what stays with the holder.
    function quote(
        uint256 externalAmount
    ) external view returns (uint256 lots, uint256 bOut, uint256 remainder) {
        lots = externalAmount / lotSize;
        bOut = lots * bPerLot;
        remainder = externalAmount - lots * lotSize;
    }

    function isOpen() external view returns (bool) {
        return activated && block.timestamp >= opensAt && bConverted < totalB;
    }
}
