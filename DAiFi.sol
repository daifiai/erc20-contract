// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/*
DAiFi (DAIFI)
Total supply: 1,000,000,000 DAIFI (18 decimals)

Allocation:
1) Compute Provider Rewards - 25%  (vesting)
2) Ecosystem Growth         - 20%  (vesting)
3) Team & Advisors          - 15%  (vesting)
4) Early Investors          - 15%  (vesting)
5) Public Sale              - 25%  (ICO, NO vesting, BUT: transfer-locked)

Vesting rules (categories 1-4):
- Duration: 4 years (linear)
- Cliff: 12 months (no tokens before cliff)

ICO rules (Public Sale, 250,000,000 tokens):
- First 50,000,000 tokens @ 0.20 USDT
- Next  100,000,000 tokens @ 0.225 USDT
- Next  100,000,000 tokens @ 0.25 USDT
- Sale cap: 60,000,000 USDT total raised
- Only owner can start/stop ICO
- Anyone can buy with USDT (buyer must approve this contract)

NEW: ICO token lock
- Tokens bought in ICO are locked from issuance until 60 days AFTER the sale ends.
- Sale ends at the earliest of:
  (a) owner calls stopICO(), OR
  (b) all 250,000,000 public sale tokens are sold.
*/

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";

contract DAiFi is ERC20, Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---- Constants ----
    uint256 public constant TOTAL_SUPPLY = 1_000_000_000 * 1e18;

    // Category caps (tokens)
    uint256 public constant CAP_COMPUTE_PROVIDER = 250_000_000 * 1e18; // 25%
    uint256 public constant CAP_ECOSYSTEM_GROWTH  = 200_000_000 * 1e18; // 20%
    uint256 public constant CAP_TEAM_ADVISORS     = 150_000_000 * 1e18; // 15%
    uint256 public constant CAP_EARLY_INVESTORS   = 150_000_000 * 1e18; // 15%
    uint256 public constant CAP_PUBLIC_SALE       = 250_000_000 * 1e18; // 25%

    // Vesting timings
    uint256 public constant CLIFF = 365 days;              // 12 months
    uint256 public constant VESTING_DURATION = 1460 days;  // ~4 years (365*4)

    // ICO tier sizes (tokens)
    uint256 public constant TIER1_SIZE = 50_000_000 * 1e18;
    uint256 public constant TIER2_SIZE = 100_000_000 * 1e18;
    uint256 public constant TIER3_SIZE = 100_000_000 * 1e18;

    // Prices in USDT with 6 decimals (USDT commonly uses 6)
    uint256 public constant PRICE_TIER1 = 200_000; // 0.20 USDT
    uint256 public constant PRICE_TIER2 = 225_000; // 0.225 USDT
    uint256 public constant PRICE_TIER3 = 250_000; // 0.25 USDT

    // ICO hard cap in USDT (6 decimals)
    uint256 public constant ICO_CAP_USDT = 60_000_000 * 1e6;

    // ICO lock duration after sale end
    uint256 public constant ICO_LOCK_AFTER_END = 60 days;

    // ---- USDT + ICO State ----
    IERC20 public immutable usdt;
    bool public icoLive;
    uint256 public usdtRaised;   // USDT(6)
    uint256 public tokensSold;   // DAIFI(18), only from public-sale pool

    // Treasury to receive USDT
    address public saleTreasury;

    // Sale end + public unlock time (set once at sale end)
    uint256 public saleEndedAt;      // 0 until ended
    uint256 public publicUnlockTime; // 0 until ended

    // Tracks how many tokens each buyer received from ICO that are still locked
    mapping(address => uint256) public icoLocked;

    // ---- Category tracking (vesting pools) ----
    // Index: 0 compute, 1 ecosystem, 2 team, 3 investors
    uint256[4] public categoryUsed;

    // ---- Vesting ----
    struct VestingSchedule {
        uint256 total;     // total tokens locked for beneficiary
        uint256 released;  // tokens already released
        uint64  start;     // vesting start timestamp
        uint64  cliff;     // cliff timestamp
        uint64  duration;  // vesting duration (seconds)
        uint8   category;  // 0..3
    }

    mapping(address => VestingSchedule[]) public vestings;

    event IcoStatusChanged(bool live);
    event SaleTreasuryChanged(address indexed treasury);
    event SaleEnded(uint256 endedAt, uint256 unlockTime);
    event TokensPurchased(address indexed buyer, uint256 usdtIn, uint256 tokensOut);
    event VestingCreated(address indexed beneficiary, uint8 indexed category, uint256 amount, uint256 start, uint256 cliff, uint256 duration);
    event VestingReleased(address indexed beneficiary, uint256 indexed vestingIndex, uint256 amount);

    constructor(address usdtAddress) ERC20("DAiFi", "DAIFI") Ownable(msg.sender) {
        require(usdtAddress != address(0), "USDT addr zero");
        usdt = IERC20(usdtAddress);
        saleTreasury = msg.sender;

        // Mint entire supply to this contract.
        _mint(address(this), TOTAL_SUPPLY);
    }

    // ---- Admin: ICO ----
    function setSaleTreasury(address treasury) external onlyOwner {
        require(treasury != address(0), "treasury zero");
        saleTreasury = treasury;
        emit SaleTreasuryChanged(treasury);
    }

    function startICO() external onlyOwner {
        require(saleEndedAt == 0, "sale already ended");
        icoLive = true;
        emit IcoStatusChanged(true);
    }

    function stopICO() external onlyOwner {
        require(icoLive, "ICO not live");
        icoLive = false;
        emit IcoStatusChanged(false);
        _endSaleIfNeeded();
    }

    // Optional: after ICO, owner can withdraw tokens held by the contract (e.g., unsold public-sale tokens)
    function withdrawTokens(address to, uint256 amount) external onlyOwner {
        require(to != address(0), "to zero");
        _transfer(address(this), to, amount);
    }

    // ---- ICO: Buy with USDT ----
    // Buyer must first call USDT.approve(thisContract, usdtAmount)
    function buyWithUSDT(uint256 usdtAmount) external nonReentrant returns (uint256 tokensOut) {
        require(icoLive, "ICO not live");
        require(saleEndedAt == 0, "sale ended");
        require(usdtAmount > 0, "usdtAmount=0");

        require(usdtRaised + usdtAmount <= ICO_CAP_USDT, "ICO cap exceeded");

        (tokensOut, ) = _quoteTokensForUSDT(usdtAmount);
        require(tokensOut > 0, "tokensOut=0");
        require(tokensSold + tokensOut <= CAP_PUBLIC_SALE, "Public sale sold out");

        // Collect USDT to treasury
        usdt.safeTransferFrom(msg.sender, saleTreasury, usdtAmount);

        // Deliver DAIFI from contract balance
        _transfer(address(this), msg.sender, tokensOut);

        // Lock ICO tokens for buyer until 60 days after sale ends
        icoLocked[msg.sender] += tokensOut;

        // Update state
        usdtRaised += usdtAmount;
        tokensSold += tokensOut;

        emit TokensPurchased(msg.sender, usdtAmount, tokensOut);

        // Auto-end sale if sold out
        if (tokensSold == CAP_PUBLIC_SALE) {
            icoLive = false;
            emit IcoStatusChanged(false);
            _endSaleIfNeeded();
        }
    }

    // Helper: previews how many tokens you'd get (no state changes)
    function previewTokensForUSDT(uint256 usdtAmount) external view returns (uint256 tokensOut) {
        (tokensOut, ) = _quoteTokensForUSDT(usdtAmount);
    }

    // ---- Vesting: Create schedules for reserved categories (1-4) ----
    // category: 0=Compute Provider Rewards, 1=Ecosystem Growth, 2=Team & Advisors, 3=Early Investors
    function createVestingSchedule(
        address beneficiary,
        uint8 category,
        uint256 amount
    ) external onlyOwner {
        require(beneficiary != address(0), "beneficiary zero");
        require(category < 4, "bad category");
        require(amount > 0, "amount=0");

        uint256 cap = _categoryCap(category);
        require(categoryUsed[category] + amount <= cap, "category cap exceeded");
        require(balanceOf(address(this)) >= amount, "insufficient contract balance");

        categoryUsed[category] += amount;

        uint64 start = uint64(block.timestamp);
        uint64 cliffTs = uint64(block.timestamp + CLIFF);
        uint64 dur = uint64(VESTING_DURATION);

        vestings[beneficiary].push(
            VestingSchedule({
                total: amount,
                released: 0,
                start: start,
                cliff: cliffTs,
                duration: dur,
                category: category
            })
        );

        emit VestingCreated(beneficiary, category, amount, start, cliffTs, dur);
    }

    // Release vested tokens from one schedule (beneficiary or owner can call)
    function releaseVested(address beneficiary, uint256 vestingIndex) external nonReentrant returns (uint256 releasedNow) {
        require(msg.sender == beneficiary || msg.sender == owner(), "not allowed");
        require(vestingIndex < vestings[beneficiary].length, "bad index");

        VestingSchedule storage v = vestings[beneficiary][vestingIndex];

        uint256 vested = _vestedAmount(v);
        require(vested > v.released, "nothing to release");

        releasedNow = vested - v.released;
        v.released = vested;

        _transfer(address(this), beneficiary, releasedNow);

        emit VestingReleased(beneficiary, vestingIndex, releasedNow);
    }

    function releasable(address beneficiary, uint256 vestingIndex) external view returns (uint256) {
        require(vestingIndex < vestings[beneficiary].length, "bad index");
        VestingSchedule memory v = vestings[beneficiary][vestingIndex];
        uint256 vested = _vestedAmount(v);
        if (vested <= v.released) return 0;
        return vested - v.released;
    }

    // ---- Lock enforcement (ICO buyers) ----
    // If an address has icoLocked > 0, they cannot transfer locked tokens:
    // - while sale is ongoing (saleEndedAt==0), OR
    // - until block.timestamp >= publicUnlockTime after the sale ends.
    // Once unlocked time passes, we lazily clear icoLocked[from] to 0.
    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && value > 0) {
            uint256 lockedAmt = icoLocked[from];
            if (lockedAmt > 0) {
                bool stillLocked = (saleEndedAt == 0) || (block.timestamp < publicUnlockTime);
                if (stillLocked) {
                    // Must keep at least lockedAmt in the wallet after transfer
                    uint256 bal = balanceOf(from);
                    require(bal >= value, "ERC20: transfer exceeds balance");
                    require(bal - value >= lockedAmt, "ICO tokens locked");
                } else {
                    // Lock expired -> clear
                    icoLocked[from] = 0;
                }
            }
        }

        super._update(from, to, value);
    }

    // ---- Internal helpers ----
    function _endSaleIfNeeded() internal {
        if (saleEndedAt != 0) return;
        saleEndedAt = block.timestamp;
        publicUnlockTime = block.timestamp + ICO_LOCK_AFTER_END;
        emit SaleEnded(saleEndedAt, publicUnlockTime);
    }

    function _categoryCap(uint8 category) internal pure returns (uint256) {
        if (category == 0) return CAP_COMPUTE_PROVIDER;
        if (category == 1) return CAP_ECOSYSTEM_GROWTH;
        if (category == 2) return CAP_TEAM_ADVISORS;
        return CAP_EARLY_INVESTORS;
    }

    function _vestedAmount(VestingSchedule memory v) internal view returns (uint256) {
        if (block.timestamp < v.cliff) return 0;

        uint256 elapsed = block.timestamp - uint256(v.start);
        if (elapsed >= uint256(v.duration)) return v.total;

        return (v.total * elapsed) / uint256(v.duration);
    }

    function _quoteTokensForUSDT(uint256 usdtAmount) internal view returns (uint256 tokensOut, uint256 usdtUsed) {
        uint256 remainingUSDT = usdtAmount;
        uint256 sold = tokensSold;

        uint256 tier1End = TIER1_SIZE;
        uint256 tier2End = TIER1_SIZE + TIER2_SIZE;
        uint256 tier3End = TIER1_SIZE + TIER2_SIZE + TIER3_SIZE; // 250M

        if (remainingUSDT > 0 && sold < tier1End) {
            uint256 availableTokens = tier1End - sold;
            (uint256 tOut, uint256 uUsed) = _buyFromTier(remainingUSDT, availableTokens, PRICE_TIER1);
            tokensOut += tOut;
            remainingUSDT -= uUsed;
            sold += tOut;
        }

        if (remainingUSDT > 0 && sold < tier2End) {
            uint256 availableTokens = tier2End - sold;
            (uint256 tOut, uint256 uUsed) = _buyFromTier(remainingUSDT, availableTokens, PRICE_TIER2);
            tokensOut += tOut;
            remainingUSDT -= uUsed;
            sold += tOut;
        }

        if (remainingUSDT > 0 && sold < tier3End) {
            uint256 availableTokens = tier3End - sold;
            (uint256 tOut, uint256 uUsed) = _buyFromTier(remainingUSDT, availableTokens, PRICE_TIER3);
            tokensOut += tOut;
            remainingUSDT -= uUsed;
            sold += tOut;
        }

        usdtUsed = usdtAmount - remainingUSDT;
    }

    function _buyFromTier(
        uint256 remainingUSDT,
        uint256 availableTokens,
        uint256 priceUSDT6
    ) internal pure returns (uint256 tokensBought, uint256 usdtSpent) {
        uint256 maxTokensByUSDT = (remainingUSDT * 1e18) / priceUSDT6;
        if (maxTokensByUSDT == 0) return (0, 0);

        tokensBought = (maxTokensByUSDT <= availableTokens) ? maxTokensByUSDT : availableTokens;
        usdtSpent = (tokensBought * priceUSDT6) / 1e18;
    }
}
