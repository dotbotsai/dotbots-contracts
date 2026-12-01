// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {ERC1155} from "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice Chainlink-style price feed (BNB/USD, 8 decimals).
interface IPriceFeed {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @notice .ai Agent ID registry (ERC-721). Holding at least one Agent ID = balanceOf > 0.
interface IAgentIdRegistry {
    function balanceOf(address account) external view returns (uint256);
}

/// @title dotBots Items
/// @notice Game items (weapons, skins, Legend Skills) as ERC-1155 tokens with a built-in fixed-price market.
/// Players list items at their own BNB price; a buyer pays and receives the items in the same transaction.
/// v1.5: listing and buying are open to any wallet (no .ai Agent ID check). Plain transfers are not gated.
/// No proxy, no upgrade. Escrowed items can only leave the contract to their buyer or back to their seller.
contract DotBotsItems is ERC1155, Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    string public constant name = "dotBots Items";
    string public constant symbol = "DBITEM";
    string public constant VERSION = "1.5";

    uint256 public constant MAX_FEE_BPS = 500; // 5%, can never be raised
    uint256 public constant MAX_PRICE = type(uint128).max;
    uint256 public constant MAX_SUPPLY_PER_ID = 1_000_000; // hard ceiling for any item id
    uint256 public constant MAX_DAILY_MINT = 10_000; // hard ceiling for the daily mint cap (all ids together)
    uint256 public constant PAY_GAS = 50_000;
    uint256 public constant MAX_SALE_PER_TX = 5; // primary skin sale: max items per buySkin call
    uint256 public constant MAX_USE_BUY_PER_TX = 50; // v1.4.1 (FACTS v231): buyAndUse max per call
    uint256 public constant MIN_FUSE_INPUT = 2;
    uint256 public constant MAX_FUSE_INPUT = 10;
    uint256 public constant MAX_FUSE_BATCH = 50;
    uint256 public constant MAX_FUSE_FEE_USD_CENTS = 1_000; // $10 hard ceiling per fusion (v1.2, FACTS v170)

    IAgentIdRegistry public immutable registry;
    IPriceFeed public immutable priceFeed; // Chainlink BNB/USD, 8 decimals (checked in constructor)

    uint256 public constant MAX_SALE_USD_CENTS = 100_000; // $1,000 hard ceiling per item for the primary sale
    uint256 public constant MIN_BNB_USD = 50e8; // feed sanity bounds (8 decimals)
    uint256 public constant MAX_BNB_USD = 100_000e8;
    uint256 public constant MIN_PRICE_AGE = 60;
    uint256 public constant MAX_PRICE_AGE_LIMIT = 1 days;
    uint256 public maxPriceAge = 1 hours; // owner can set within [MIN_PRICE_AGE, MAX_PRICE_AGE_LIMIT]

    struct Item {
        bool exists;
        uint64 maxSupply; // fixed at creation, can never change
        uint64 minted; // total ever minted
    }

    struct Listing {
        address seller;
        uint32 feeBps; // fee in force when listed; a later fee cut applies at once, a rise never does
        uint64 qty; // items still for sale
        uint128 priceEach; // wei per item
        uint256 id;
    }

    mapping(uint256 => Item) private _items;
    mapping(uint256 => string) private _uris;
    uint256[] private _itemIds;

    address public minter; // team game server key; owner can replace or revoke (set to 0) at any time
    uint256 public dailyMintCap; // items per UTC day, all ids together, <= MAX_DAILY_MINT
    mapping(uint256 => uint256) public mintedOnDay; // day index (timestamp / 1 days) => items minted

    address public feeRecipient;
    uint256 public feeBps;

    uint256 public nextListingId = 1;
    mapping(uint256 => Listing) private _listings;
    uint256 public activeListings;
    mapping(uint256 => uint256) public escrowed; // item id => items held for live listings

    /// @notice Fusion recipe per input id: burn `inputQty` of `inputId`, get 1 of `outputId` (e.g. 3 Common Sword -> 1 Rare Sword).
    struct Recipe {
        uint64 inputQty; // 0 = no recipe
        uint256 outputId;
    }

    mapping(uint256 => Recipe) public recipes;
    /// @notice Fusion fee per input id in US cents per fusion (0 = free). Paid in BNB at the live Chainlink
    /// BNB/USD price to feeRecipient; overpay refunded in the same tx (v1.2, FACTS v170).
    mapping(uint256 => uint256) public fuseFeeUsdCents;
    uint256 public totalFusions;

    mapping(address => uint256) public pendingWithdrawals;
    uint256 public totalPending;

    uint256 public totalVolume;
    uint256 public totalSales;

    event ItemCreated(uint256 indexed id, uint256 maxSupply, string uri);
    event ItemURIUpdated(uint256 indexed id, string uri);
    event MinterUpdated(address indexed oldMinter, address indexed newMinter);
    event DailyMintCapUpdated(uint256 oldCap, uint256 newCap);
    event ItemMinted(uint256 indexed id, address indexed to, uint256 qty);
    event Listed(uint256 indexed listingId, uint256 indexed id, address indexed seller, uint256 qty, uint256 priceEach);
    event PriceUpdated(uint256 indexed listingId, uint256 oldPriceEach, uint256 newPriceEach);
    event Cancelled(uint256 indexed listingId, address indexed seller, uint256 qtyReturned);
    event Sold(
        uint256 indexed listingId,
        uint256 indexed id,
        address indexed buyer,
        address seller,
        uint256 qty,
        uint256 priceEach,
        uint256 fee
    );
    event RecipeSet(uint256 indexed inputId, uint256 inputQty, uint256 indexed outputId);
    event Fused(address indexed owner, uint256 indexed inputId, uint256 indexed outputId, uint256 burned, uint256 minted);
    event FuseFeeSet(uint256 indexed inputId, uint256 oldUsdCents, uint256 newUsdCents);
    event FuseFeePaid(address indexed owner, uint256 indexed inputId, uint256 usdCents, uint256 bnbPaid, address recipient);
    event UsableSet(uint256 indexed id, bool usable);
    event ItemUsed(address indexed owner, uint256 indexed id, uint256 qty);
    event PaymentDeferred(address indexed to, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);
    event FeeUpdated(uint256 oldBps, uint256 newBps);
    event FeeRecipientUpdated(address indexed oldRecipient, address indexed newRecipient);

    error ZeroAddress();
    error FeeTooHigh();
    error ItemExists();
    error NoSuchItem();
    error BadSupply();
    error AlreadyMinted();
    error NotMinter();
    error CapTooHigh();
    error MaxSupplyReached();
    error DailyCapReached();
    error BadQuantity();
    error BadPrice();
    error BadRecipient();
    error NotListed();
    error NotSeller();
    error OwnListing();
    error PriceAboveMax();
    error WrongPayment();
    error NothingToWithdraw();
    error TransferFailed();
    error RenounceDisabled();
    error BadRecipe();
    error NoRecipe();
    error FusionLocked();
    error NotForSale();
    error NotSaleItem();
    error SaleOnly();
    error BadFeed();
    error StalePrice();
    error TokenNotAllowed();
    error BadToken();
    error BadAge();
    error NotUsable();
    error BadWindow();
    error SaleNotOpen();
    error SaleClosed();
    error UseOnly();

    constructor(
        address owner_,
        address registry_,
        address feeRecipient_,
        uint256 feeBps_,
        uint256 dailyMintCap_,
        address priceFeed_
    ) ERC1155("") Ownable(owner_) {
        if (owner_ == address(0) || registry_ == address(0) || feeRecipient_ == address(0) || priceFeed_ == address(0))
        {
            revert ZeroAddress();
        }
        if (IPriceFeed(priceFeed_).decimals() != 8) revert BadFeed();
        priceFeed = IPriceFeed(priceFeed_);
        if (feeBps_ > MAX_FEE_BPS) revert FeeTooHigh();
        if (dailyMintCap_ > MAX_DAILY_MINT) revert CapTooHigh();
        registry = IAgentIdRegistry(registry_);
        feeRecipient = feeRecipient_;
        feeBps = feeBps_;
        dailyMintCap = dailyMintCap_;
    }

    // ================================================================== items + mint

    function uri(uint256 id) public view override returns (string memory) {
        return _uris[id];
    }

    /// @notice Owner creates an item id with a fixed max supply. Supply can never be changed later.
    function createItem(uint256 id, uint256 maxSupply, string calldata uri_) external onlyOwner {
        if (_items[id].exists) revert ItemExists();
        if (maxSupply == 0 || maxSupply > MAX_SUPPLY_PER_ID) revert BadSupply();
        _items[id] = Item({exists: true, maxSupply: uint64(maxSupply), minted: 0});
        _uris[id] = uri_;
        _itemIds.push(id);
        emit ItemCreated(id, maxSupply, uri_);
        emit URI(uri_, id);
    }

    /// @notice Metadata can be fixed only until the first item of that id is minted; then it is frozen forever.
    function setItemURI(uint256 id, string calldata uri_) external onlyOwner {
        Item memory it = _items[id];
        if (!it.exists) revert NoSuchItem();
        if (it.minted != 0) revert AlreadyMinted();
        _uris[id] = uri_;
        emit ItemURIUpdated(id, uri_);
        emit URI(uri_, id);
    }

    function setMinter(address m) external onlyOwner {
        emit MinterUpdated(minter, m);
        minter = m;
    }

    function setDailyMintCap(uint256 cap) external onlyOwner {
        if (cap > MAX_DAILY_MINT) revert CapTooHigh();
        emit DailyMintCapUpdated(dailyMintCap, cap);
        dailyMintCap = cap;
    }

    /// @notice Minter (game server) mints rewards. Limited by each id's max supply and the daily cap.
    function mint(address to, uint256 id, uint256 qty) external nonReentrant whenNotPaused {
        if (msg.sender != minter || msg.sender == address(0)) revert NotMinter();
        if (to == address(0) || to == address(this)) revert BadRecipient();
        if (qty == 0) revert BadQuantity();
        Item storage it = _items[id];
        if (!it.exists) revert NoSuchItem();
        if (saleOnly[id]) revert SaleOnly(); // skins + Rare Legend: only the primary sale creates them, never the minter
        if (uint256(it.minted) + qty > it.maxSupply) revert MaxSupplyReached();
        uint256 day = block.timestamp / 1 days;
        if (mintedOnDay[day] + qty > dailyMintCap) revert DailyCapReached();
        it.minted += uint64(qty);
        mintedOnDay[day] += qty;
        emit ItemMinted(id, to, qty);
        _mint(to, id, qty, "");
    }

    // ================================================================== primary sale (skins only)

    /// @notice Fixed USD price per item for the team's primary sale, in US cents (500 = $5). 0 = not on sale.
    /// Paid in BNB at the live Chainlink BNB/USD price (buySkin) or in an allowlisted USD stablecoin (buySkinToken).
    mapping(uint256 => uint256) public salePriceUsdCents;
    /// @notice Allowlisted stablecoins for buySkinToken => their decimals (0 = not allowed). Valued 1 token = $1.
    mapping(address => uint8) public payTokenDecimals;
    uint256 public totalPrimarySold;
    uint256 public totalPrimaryUsdCents;
    /// @notice Items paid for and used in the same tx via buyAndUse (never minted). v1.4.1.
    uint256 public totalUsedOnBuy;

    event SalePriceSet(uint256 indexed id, uint256 oldUsdCents, uint256 newUsdCents);
    event PayTokenSet(address indexed token, uint8 decimals);
    event MaxPriceAgeUpdated(uint256 oldAge, uint256 newAge);
    event PrimarySold(
        uint256 indexed id,
        address indexed buyer,
        uint256 qty,
        uint256 usdCentsEach,
        address payToken, // address(0) = BNB
        uint256 paid, // wei or token units actually kept
        address indexed recipient
    );

    /// @notice Owner sets the primary-sale USD price in cents. Only fusion-locked ids (skins) can be put on sale,
    /// so weapons stay minter-only. 0 takes the id off sale.
    function setSalePrice(uint256 id, uint256 usdCentsEach) external onlyOwner {
        if (!_items[id].exists) revert NoSuchItem();
        if (usdCentsEach != 0 && !saleOnly[id] && !openSale[id]) revert NotSaleItem();
        if (usdCentsEach > MAX_SALE_USD_CENTS) revert BadPrice();
        if (usdCentsEach != 0 && saleClosed(id)) revert SaleClosed(); // v1.3: an ended window never reopens
        emit SalePriceSet(id, salePriceUsdCents[id], usdCentsEach);
        salePriceUsdCents[id] = usdCentsEach;
    }

    /// @notice Owner allows (or with allowed=false removes) a USD stablecoin. Its decimals are read from the token.
    function setPayToken(address token, bool allowed) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        uint8 d;
        if (allowed) {
            d = IERC20Metadata(token).decimals();
            if (d < 2 || d > 30) revert BadToken();
        }
        payTokenDecimals[token] = d;
        emit PayTokenSet(token, d);
    }

    function setMaxPriceAge(uint256 age) external onlyOwner {
        if (age < MIN_PRICE_AGE || age > MAX_PRICE_AGE_LIMIT) revert BadAge();
        emit MaxPriceAgeUpdated(maxPriceAge, age);
        maxPriceAge = age;
    }

    /// @notice Live BNB/USD (8 decimals). Reverts if the feed is stale, non-positive, in the future or out of bounds.
    function bnbUsd() public view returns (uint256) {
        (, int256 answer,, uint256 updatedAt,) = priceFeed.latestRoundData();
        if (answer <= 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > maxPriceAge) {
            revert StalePrice();
        }
        if (uint256(answer) < MIN_BNB_USD || uint256(answer) > MAX_BNB_USD) revert StalePrice();
        return uint256(answer);
    }

    /// @notice BNB cost in wei for `qty` of `id` right now (rounded up). Send at least this; extra is refunded.
    function quoteBnb(uint256 id, uint256 qty) public view returns (uint256) {
        uint256 cents = salePriceUsdCents[id];
        if (cents == 0) revert NotForSale();
        return _centsToWei(cents * qty);
    }

    /// @dev US cents -> BNB wei at the live feed, rounded up. cents * 1e16 = USD 18-dec; * 1e8 / rate.
    function _centsToWei(uint256 cents) private view returns (uint256) {
        uint256 r = bnbUsd();
        return (cents * 1e24 + r - 1) / r;
    }

    /// @notice Token units for `qty` of `id` in an allowlisted stablecoin.
    function quoteToken(uint256 id, uint256 qty, address token) public view returns (uint256) {
        uint256 cents = salePriceUsdCents[id];
        if (cents == 0) revert NotForSale();
        uint8 d = payTokenDecimals[token];
        if (d == 0) revert TokenNotAllowed();
        return cents * qty * 10 ** (d - 2);
    }

    /// @notice Buy `qty` (1..5) new items of `id` paying BNB at the live USD price. Open to any wallet (no Agent ID).
    /// Send at least quoteBnb(id, qty); any extra is refunded to the buyer in the same tx (kept for the buyer's
    /// withdraw() if the refund push fails). The cost goes to feeRecipient (the Safe), same push/withdraw rule.
    function buySkin(uint256 id, uint256 qty) external payable nonReentrant whenNotPaused {
        uint256 cents = _checkSale(id, qty);
        uint256 cost = quoteBnb(id, qty);
        if (msg.value < cost) revert WrongPayment();
        address r = feeRecipient;
        emit PrimarySold(id, msg.sender, qty, cents, address(0), cost, r);
        _mintSale(id, qty, cents);
        _pay(r, cost);
        if (msg.value > cost) _pay(msg.sender, msg.value - cost);
    }

    /// @notice Buy `qty` (1..5) new items of `id` paying an allowlisted USD stablecoin (approve quoteToken first).
    /// The exact amount is pulled straight from the buyer to feeRecipient (the Safe); nothing stays here.
    function buySkinToken(uint256 id, uint256 qty, address token) external nonReentrant whenNotPaused {
        uint256 cents = _checkSale(id, qty);
        uint256 amount = quoteToken(id, qty, token);
        address r = feeRecipient;
        uint256 before = IERC20(token).balanceOf(r);
        IERC20(token).safeTransferFrom(msg.sender, r, amount);
        if (IERC20(token).balanceOf(r) - before != amount) revert BadToken(); // no fee-on-transfer tokens
        emit PrimarySold(id, msg.sender, qty, cents, token, amount, r);
        _mintSale(id, qty, cents);
    }

    // ---------------------------------------------------------- buy-and-use (v1.4.1, FACTS v231)

    /// @notice Pay for `qty` (1..50) of a usable priced id and use them in the same tx: nothing is minted, no
    /// tradable token is left; the game reads ItemUsed (weapon uses, repairs). BNB at the live USD price, any extra
    /// refunded (or kept for withdraw() if the refund push fails). Open to any wallet. Does not count toward maxSupply.
    function buyAndUse(uint256 id, uint256 qty) external payable nonReentrant whenNotPaused {
        uint256 cents = _checkUseSale(id, qty);
        uint256 cost = _centsToWei(cents * qty);
        if (msg.value < cost) revert WrongPayment();
        address r = feeRecipient;
        _recordUseSale(id, qty, cents, address(0), cost, r);
        _pay(r, cost);
        if (msg.value > cost) _pay(msg.sender, msg.value - cost);
    }

    /// @notice Same as buyAndUse, paying an allowlisted USD stablecoin (approve quoteToken(id, qty, token) first).
    function buyAndUseToken(uint256 id, uint256 qty, address token) external nonReentrant whenNotPaused {
        uint256 cents = _checkUseSale(id, qty);
        uint256 amount = quoteToken(id, qty, token);
        address r = feeRecipient;
        uint256 before = IERC20(token).balanceOf(r);
        IERC20(token).safeTransferFrom(msg.sender, r, amount);
        if (IERC20(token).balanceOf(r) - before != amount) revert BadToken(); // no fee-on-transfer tokens
        _recordUseSale(id, qty, cents, token, amount, r);
    }

    function _checkUseSale(uint256 id, uint256 qty) private view returns (uint256 cents) {
        if (!usable[id]) revert NotUsable();
        cents = salePriceUsdCents[id];
        if (cents == 0) revert NotForSale();
        if (qty == 0 || qty > MAX_USE_BUY_PER_TX) revert BadQuantity();
        SaleWindow memory w = saleWindow[id];
        if (w.end != 0 && (block.timestamp < w.start || block.timestamp >= w.end)) revert SaleNotOpen();
    }

    function _recordUseSale(uint256 id, uint256 qty, uint256 cents, address token, uint256 paid, address r) private {
        totalPrimarySold += qty;
        totalPrimaryUsdCents += cents * qty;
        totalUsedOnBuy += qty;
        emit PrimarySold(id, msg.sender, qty, cents, token, paid, r);
        emit ItemUsed(msg.sender, id, qty);
    }

    function _checkSale(uint256 id, uint256 qty) private view returns (uint256 cents) {
        if (useOnly[id]) revert UseOnly(); // v1.4.1: use/repair ids are sold only through buyAndUse
        cents = salePriceUsdCents[id];
        if (cents == 0) revert NotForSale();
        if (qty == 0 || qty > MAX_SALE_PER_TX) revert BadQuantity();
        SaleWindow memory w = saleWindow[id];
        if (w.end != 0 && (block.timestamp < w.start || block.timestamp >= w.end)) revert SaleNotOpen();
        // v1.4 (FACTS v213): no Agent ID gate on primary sale; any wallet may buy.
        Item storage it = _items[id];
        if (uint256(it.minted) + qty > it.maxSupply) revert MaxSupplyReached();
    }

    function _mintSale(uint256 id, uint256 qty, uint256 cents) private {
        _items[id].minted += uint64(qty);
        totalPrimarySold += qty;
        totalPrimaryUsdCents += cents * qty;
        emit ItemMinted(id, msg.sender, qty);
        _mint(msg.sender, id, qty, ""); // ERC-1155 receiver check for contract buyers
    }

    // ================================================================== fusion

    /// @notice Owner sets or changes a recipe. `inputQty` 0 removes it. Output must be a different existing id.
    /// @notice Ids that can never be a fusion input or output (skins). One-way: no unlock exists.
    mapping(uint256 => bool) public fusionLocked;

    event FusionLockedSet(uint256 indexed id);

    /// @notice Ids only the primary sale can create (never the minter, never a fusion output). One-way.
    /// A saleOnly id may still be a fusion INPUT unless it is also fusionLocked (v1.1, FACTS v162).
    mapping(uint256 => bool) public saleOnly;

    event SaleOnlySet(uint256 indexed id);

    /// @notice Ids the primary sale may sell WHILE the minter and fusion can still create them (v1.2, FACTS v172:
    /// weapon Normal $2 / Rare $6). One-way. Sale, minter and fusion all share the id's max supply.
    mapping(uint256 => bool) public openSale;

    event OpenSaleSet(uint256 indexed id);

    function allowSale(uint256 id) external onlyOwner {
        if (!_items[id].exists) revert NoSuchItem();
        if (openSale[id]) return;
        openSale[id] = true;
        emit OpenSaleSet(id);
    }

    /// @notice Permanently exclude `id` from fusion (as input and as output) and make it sale-only (skins).
    /// Clears any recipe using it as input.
    function lockFusion(uint256 id) external onlyOwner {
        if (!_items[id].exists) revert NoSuchItem();
        _lockFusion(id);
    }

    function _lockFusion(uint256 id) private {
        fusionLocked[id] = true;
        delete recipes[id];
        _clearFuseFee(id);
        emit FusionLockedSet(id);
        _setSaleOnly(id);
    }

    /// @notice Permanently make `id` sale-only (minter blocked, never a fusion output) while it may stay a fusion
    /// input (Rare Legend Skills: 3 Rare -> 1 Super Rare). Only before anything of `id` exists.
    function setSaleOnly(uint256 id) external onlyOwner {
        if (!_items[id].exists) revert NoSuchItem();
        if (_items[id].minted != 0) revert AlreadyMinted();
        _setSaleOnly(id);
    }

    function _setSaleOnly(uint256 id) private {
        if (saleOnly[id]) return;
        saleOnly[id] = true;
        emit SaleOnlySet(id);
    }

    function setRecipe(uint256 inputId, uint256 inputQty, uint256 outputId) external onlyOwner {
        if (inputQty == 0) {
            delete recipes[inputId];
            _clearFuseFee(inputId);
            emit RecipeSet(inputId, 0, 0);
            return;
        }
        if (inputQty < MIN_FUSE_INPUT || inputQty > MAX_FUSE_INPUT) revert BadRecipe();
        if (!_items[inputId].exists || !_items[outputId].exists || inputId == outputId) revert BadRecipe();
        if (fusionLocked[inputId] || fusionLocked[outputId] || saleOnly[outputId]) revert FusionLocked();
        recipes[inputId] = Recipe({inputQty: uint64(inputQty), outputId: outputId});
        emit RecipeSet(inputId, inputQty, outputId);
    }

    /// @notice Owner sets the fee for fusing `inputId`, in US cents per fusion (0 = free). Needs a recipe.
    function setFuseFee(uint256 inputId, uint256 usdCents) external onlyOwner {
        if (recipes[inputId].inputQty == 0) revert NoRecipe();
        if (usdCents > MAX_FUSE_FEE_USD_CENTS) revert BadPrice();
        emit FuseFeeSet(inputId, fuseFeeUsdCents[inputId], usdCents);
        fuseFeeUsdCents[inputId] = usdCents;
    }

    function _clearFuseFee(uint256 inputId) private {
        uint256 old = fuseFeeUsdCents[inputId];
        if (old == 0) return;
        delete fuseFeeUsdCents[inputId];
        emit FuseFeeSet(inputId, old, 0);
    }

    /// @notice BNB wei to send for `times` fusions of `inputId` right now (rounded up). 0 if the recipe is free.
    function quoteFuseBnb(uint256 inputId, uint256 times) public view returns (uint256) {
        uint256 cents = fuseFeeUsdCents[inputId];
        return cents == 0 ? 0 : _centsToWei(cents * times);
    }

    /// @notice Burn `times * inputQty` of your own `inputId` and receive `times` of the recipe output, in one tx.
    /// Only items in your wallet count (listed items sit in escrow: cancel the listing first).
    /// Output counts toward its max supply. Not limited by the minter's daily cap.
    /// Paid recipe: send at least quoteFuseBnb(inputId, times); the fee goes to feeRecipient (the Safe), any extra is
    /// refunded in the same tx (push with withdraw() fallback). Free recipe: send 0.
    function fuse(uint256 inputId, uint256 times) external payable nonReentrant whenNotPaused {
        Recipe memory r = recipes[inputId];
        if (r.inputQty == 0) revert NoRecipe();
        if (fusionLocked[r.outputId] || saleOnly[r.outputId]) revert FusionLocked(); // recipe set before output locked
        if (times == 0 || times > MAX_FUSE_BATCH) revert BadQuantity();
        Item storage out = _items[r.outputId];
        if (uint256(out.minted) + times > out.maxSupply) revert MaxSupplyReached();
        uint256 cents = fuseFeeUsdCents[inputId] * times;
        uint256 cost = cents == 0 ? 0 : _centsToWei(cents);
        if (cost == 0 ? msg.value != 0 : msg.value < cost) revert WrongPayment();
        uint256 burnQty = uint256(r.inputQty) * times;
        out.minted += uint64(times);
        totalFusions += times;
        emit Fused(msg.sender, inputId, r.outputId, burnQty, times);
        _burn(msg.sender, inputId, burnQty); // reverts on insufficient balance
        _mint(msg.sender, r.outputId, times, "");
        if (cost != 0) {
            address fr = feeRecipient;
            emit FuseFeePaid(msg.sender, inputId, cents, cost, fr);
            _pay(fr, cost);
            if (msg.value > cost) _pay(msg.sender, msg.value - cost);
        }
    }


    // ================================================================== sale windows (v1.3, FACTS v177)

    /// @notice Time-limited primary sale for `id` (season pass, holiday skins): buySkin/buySkinToken only work
    /// while start <= now < end. One-way: once set it can never be removed, end can only move earlier, start can
    /// not move once the window opened, and after end the id can never be put on sale again (no reopen, no resale
    /// by the team). Ids without a window keep selling whenever priced (permanent skins, weapons, Repair Kit).
    struct SaleWindow {
        uint64 start;
        uint64 end; // 0 = no window
    }

    mapping(uint256 => SaleWindow) public saleWindow;

    event SaleWindowSet(uint256 indexed id, uint256 start, uint256 end);

    function setSaleWindow(uint256 id, uint256 start, uint256 end) external onlyOwner {
        if (!_items[id].exists) revert NoSuchItem();
        if (!saleOnly[id] && !openSale[id]) revert NotSaleItem();
        if (start >= end || end > type(uint64).max || end < block.timestamp) revert BadWindow();
        SaleWindow memory old = saleWindow[id];
        if (old.end != 0) {
            if (block.timestamp >= old.end) revert SaleClosed();
            if (end > old.end) revert BadWindow(); // end only earlier
            if (block.timestamp >= old.start && start != old.start) revert BadWindow(); // opened: start fixed
            if (start < old.start && start < block.timestamp) revert BadWindow(); // no back-dating
        } else if (start < block.timestamp) {
            start = block.timestamp; // a new window never starts in the past
            if (start >= end) revert BadWindow();
        }
        saleWindow[id] = SaleWindow(uint64(start), uint64(end));
        emit SaleWindowSet(id, start, end);
    }

    /// @notice True once `id`'s sale window has ended (forever).
    function saleClosed(uint256 id) public view returns (bool) {
        uint64 e = saleWindow[id].end;
        return e != 0 && block.timestamp >= e;
    }

    /// @notice True if `id` can be bought right now (priced and inside its window if it has one).
    function saleOpen(uint256 id) external view returns (bool) {
        if (salePriceUsdCents[id] == 0) return false;
        SaleWindow memory w = saleWindow[id];
        return w.end == 0 || (block.timestamp >= w.start && block.timestamp < w.end);
    }

    /// @notice Permanently exclude `id` from fusion (input and output) WITHOUT making it sale-only, so the minter
    /// can still create it (season skin: tier-30 reward). One-way.
    function banFusion(uint256 id) external onlyOwner {
        if (!_items[id].exists) revert NoSuchItem();
        fusionLocked[id] = true;
        delete recipes[id];
        _clearFuseFee(id);
        emit FusionLockedSet(id);
    }

    // ================================================================== use (slot, v1.2)

    /// @notice Ids a holder may burn with useItem (e.g. a future Repair Kit). None at deploy; owner toggles.
    mapping(uint256 => bool) public usable;

    function setUsable(uint256 id, bool on) external onlyOwner {
        if (!_items[id].exists) revert NoSuchItem();
        if (useOnly[id] && !on) revert UseOnly(); // pause a use id with setSalePrice(id, 0) instead
        usable[id] = on;
        emit UsableSet(id, on);
    }

    /// @notice Ids that exist only as a paid use (weapon uses, repairs; v1.4.1, Hub gate G-items141-2511): never a
    /// token, so buySkin, the minter, fusion and the market can't create or sell them. One-way, only before anything
    /// of `id` exists. Also fusion-locks, makes sale-only and usable, so setSalePrice is the only call left.
    mapping(uint256 => bool) public useOnly;

    event UseOnlySet(uint256 indexed id);

    function setUseOnly(uint256 id) external onlyOwner {
        if (!_items[id].exists) revert NoSuchItem();
        if (_items[id].minted != 0) revert AlreadyMinted();
        if (useOnly[id]) return;
        useOnly[id] = true;
        emit UseOnlySet(id);
        _lockFusion(id);
        usable[id] = true;
        emit UsableSet(id, true);
    }

    /// @notice Burn `qty` of your own usable `id`; the game reads ItemUsed. Wallet items only (not escrow).
    function useItem(uint256 id, uint256 qty) external nonReentrant whenNotPaused {
        if (!usable[id]) revert NotUsable();
        if (qty == 0 || qty > MAX_FUSE_BATCH) revert BadQuantity();
        emit ItemUsed(msg.sender, id, qty);
        _burn(msg.sender, id, qty);
    }

    // ================================================================== market

    /// @notice List `qty` of item `id` at `priceEach` wei. Items move into escrow in this contract.
    function list(uint256 id, uint256 qty, uint256 priceEach)
        external
        nonReentrant
        whenNotPaused
        returns (uint256 listingId)
    {
        if (!_items[id].exists) revert NoSuchItem();
        if (qty == 0 || qty > MAX_SUPPLY_PER_ID) revert BadQuantity();
        if (priceEach == 0 || priceEach > MAX_PRICE) revert BadPrice();
        if (useOnly[id]) revert UseOnly();
        // v1.5: no Agent ID check; any wallet can list (use-only items still cannot be listed).
        listingId = nextListingId++;
        _listings[listingId] = Listing({
            seller: msg.sender, feeBps: uint32(feeBps), qty: uint64(qty), priceEach: uint128(priceEach), id: id
        });
        activeListings++;
        escrowed[id] += qty;
        emit Listed(listingId, id, msg.sender, qty, priceEach);
        _move(msg.sender, address(this), id, qty); // reverts on insufficient balance
    }

    function updatePrice(uint256 listingId, uint256 newPriceEach) external nonReentrant whenNotPaused {
        Listing storage l = _listings[listingId];
        if (l.seller == address(0)) revert NotListed();
        if (l.seller != msg.sender) revert NotSeller();
        if (newPriceEach == 0 || newPriceEach > MAX_PRICE) revert BadPrice();
        emit PriceUpdated(listingId, l.priceEach, newPriceEach);
        l.priceEach = uint128(newPriceEach);
    }

    /// @notice Seller takes back the unsold items. Always available, also while paused.
    function cancel(uint256 listingId) external nonReentrant {
        Listing memory l = _listings[listingId];
        if (l.seller == address(0)) revert NotListed();
        if (l.seller != msg.sender) revert NotSeller();
        delete _listings[listingId];
        activeListings--;
        escrowed[l.id] -= l.qty;
        emit Cancelled(listingId, l.seller, l.qty);
        _move(address(this), l.seller, l.id, l.qty);
    }

    /// @notice Buy `qty` items from a listing. `maxPriceEach` protects against a price change in the same block.
    /// Overpayment is refunded in the same transaction.
    function buy(uint256 listingId, uint256 qty, uint256 maxPriceEach) external payable nonReentrant whenNotPaused {
        Listing memory l = _listings[listingId];
        if (l.seller == address(0)) revert NotListed();
        if (l.seller == msg.sender) revert OwnListing();
        if (qty == 0 || qty > l.qty) revert BadQuantity();
        if (l.priceEach > maxPriceEach) revert PriceAboveMax();
        // v1.4 (FACTS v213): buying from the market is open to any wallet; listing still needs an Agent ID.
        uint256 cost = uint256(l.priceEach) * qty;
        if (msg.value < cost) revert WrongPayment();

        if (qty == l.qty) {
            delete _listings[listingId];
            activeListings--;
        } else {
            _listings[listingId].qty = l.qty - uint64(qty);
        }
        escrowed[l.id] -= qty;
        uint256 bps = l.feeBps < feeBps ? l.feeBps : feeBps;
        uint256 fee = (cost * bps) / 10_000;
        totalVolume += cost;
        totalSales += qty;
        emit Sold(listingId, l.id, msg.sender, l.seller, qty, l.priceEach, fee);

        _safeTransferFrom(address(this), msg.sender, l.id, qty, ""); // ERC-1155 receiver check for contract buyers
        _pay(l.seller, cost - fee);
        if (fee != 0) _pay(feeRecipient, fee);
        uint256 refund = msg.value - cost;
        if (refund != 0) {
            (bool ok,) = msg.sender.call{value: refund}("");
            if (!ok) revert TransferFailed();
        }
    }

    /// @notice Pull a deferred payment. Always available, also while paused.
    function withdraw() external nonReentrant {
        uint256 amount = pendingWithdrawals[msg.sender];
        if (amount == 0) revert NothingToWithdraw();
        pendingWithdrawals[msg.sender] = 0;
        totalPending -= amount;
        emit Withdrawn(msg.sender, amount);
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    /// @dev Escrow moves with no receiver hook: into this contract (which has no ERC-1155 receiver, so nobody
    /// can send items here by safeTransferFrom) and back to the seller who deposited them.
    function _move(address from, address to, uint256 id, uint256 qty) private {
        uint256[] memory ids = new uint256[](1);
        uint256[] memory vals = new uint256[](1);
        ids[0] = id;
        vals[0] = qty;
        _update(from, to, ids, vals);
    }

    /// @dev Push with a gas cap; if the receiver reverts or needs more gas, keep it for withdraw().
    function _pay(address to, uint256 amount) private {
        bool ok;
        assembly ("memory-safe") {
            ok := call(PAY_GAS, to, amount, 0, 0, 0, 0)
        }
        if (!ok) {
            pendingWithdrawals[to] += amount;
            totalPending += amount;
            emit PaymentDeferred(to, amount);
        }
    }

    // ================================================================== views

    function getItem(uint256 id) external view returns (bool exists, uint256 maxSupply, uint256 minted, string memory uri_) {
        Item memory it = _items[id];
        return (it.exists, it.maxSupply, it.minted, _uris[id]);
    }

    function itemIds() external view returns (uint256[] memory) {
        return _itemIds;
    }

    function getListing(uint256 listingId)
        external
        view
        returns (address seller, uint256 id, uint256 qty, uint256 priceEach, uint256 feeBpsNow)
    {
        Listing memory l = _listings[listingId];
        if (l.seller == address(0)) return (address(0), 0, 0, 0, 0);
        return (l.seller, l.id, l.qty, l.priceEach, l.feeBps < feeBps ? l.feeBps : feeBps);
    }

    function mintedToday() external view returns (uint256) {
        return mintedOnDay[block.timestamp / 1 days];
    }

    function hasAgentId(address a) external view returns (bool) {
        return registry.balanceOf(a) != 0;
    }

    // ================================================================== owner

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function setFee(uint256 newBps) external onlyOwner {
        if (newBps > MAX_FEE_BPS) revert FeeTooHigh();
        emit FeeUpdated(feeBps, newBps);
        feeBps = newBps;
    }

    function setFeeRecipient(address r) external onlyOwner {
        if (r == address(0)) revert ZeroAddress();
        emit FeeRecipientUpdated(feeRecipient, r);
        feeRecipient = r;
    }

    // ================================================================== v1.5 migration (one-time)

    /// @notice True until the owner calls closeMigration(); after that migrateMint is gone forever.
    bool public migrationOpen = true;

    event Migrated(address indexed to, uint256 indexed id, uint256 qty);
    event MigrationClosed();

    error MigrationClosedErr();

    /// @notice Re-issue the v1.4.1 balances 1:1. Owner only, only while migrationOpen, within maxSupply.
    function migrateMint(address[] calldata to, uint256[] calldata ids, uint256[] calldata qtys) external onlyOwner {
        if (!migrationOpen) revert MigrationClosedErr();
        if (to.length != ids.length || to.length != qtys.length || to.length == 0 || to.length > 50) revert BadQuantity();
        for (uint256 i; i < to.length; ++i) {
            Item storage it = _items[ids[i]];
            if (!it.exists) revert NoSuchItem();
            if (to[i] == address(0)) revert ZeroAddress();
            if (qtys[i] == 0 || uint256(it.minted) + qtys[i] > it.maxSupply) revert BadQuantity();
            it.minted += uint64(qtys[i]);
            emit Migrated(to[i], ids[i], qtys[i]);
            _mint(to[i], ids[i], qtys[i], "");
        }
    }

    /// @notice One-way: closes migrateMint forever.
    function closeMigration() external onlyOwner {
        if (!migrationOpen) revert MigrationClosedErr();
        migrationOpen = false;
        emit MigrationClosed();
    }

    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }
}
