# dotBots contracts

Source code of the dotBots smart contracts on BNB Smart Chain (chain id 56). One fully on-chain pixel bot per .ai Agent ID.

The files in this repo are byte-identical to the source verified on BscScan and Sourcify.

## Contracts

| Contract | Address | Source |
|---|---|---|
| dotBots (ERC-721) | 0x4123F0f5ca048780C0c91aBC0c7ac12c77a0bF69 | src/DotBots.sol |
| dotBots Market v2 | 0x8F9ca488C7684CDc96D8499ca73479Dd72EA9Ac3 | contracts/DotBotsMarketV2.sol |
| dotBots Items v1.5 (ERC-1155) | 0x6B45726A63587dd419C66B0f7581815aeeAdf5cc | contracts/DotBotsItems.sol |

- Verified: https://bscscan.com/address/0x4123F0f5ca048780C0c91aBC0c7ac12c77a0bF69#code
- Verified: https://bscscan.com/address/0x8F9ca488C7684CDc96D8499ca73479Dd72EA9Ac3#code
- Verified: https://bscscan.com/address/0x6B45726A63587dd419C66B0f7581815aeeAdf5cc#code
- Items v1.5 compiler: solc v0.8.37+commit.f401782d, optimizer on, 200 runs, via-IR, EVM osaka.
- Older Items v1.4.1 at 0x1d85B71259e24A9132a7f492cC99a9d124272f78 is paused and replaced by Items v1.5. Do not use it.
- Compiler: solc v0.8.37+commit.f401782d, optimizer on, 200 runs.
- Agent ID registry read by dotBots: 0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F (view calls only).
- Earlier test versions (minting closed, not part of this submission): v1 0x365d95E25384e3AAA5E07aee32eC15C59213f41e, v2 0x91591bE77FEAB8e961ae26f5d0F2Efd93177595F, V3.0 0x2df728fF596DAE50A7Fd3f367E7BaA460fF444E2, V3.1 0x2262f8c1E5Ff5d808084c74db41d349Af094f9EF. The live dotBots NFT contract is V3.2 0x4123F0f5ca048780C0c91aBC0c7ac12c77a0bF69, owned by the team's 2-of-3 Safe.

## Live event: Genesis Clash

- First mainnet event of the dotBots League on BNB Chain, 2026-11-30 16:00 UTC to 2026-12-07 16:00 UTC.
- Prize pool 500 USDT: 1st 300, 2nd 100, 3rd 50, plus 50 for the best post about dotBots.
- To receive a prize, a bot must have a .ai name (Agent ID) bound to it on-chain, and the player must link X in game (more than 200 followers) and follow @dotBots_ai. Bots without a .ai name stay ranked but get no prize.
- Final board read at 2026-12-07 16:07 UTC. Winners announced 2026-12-08: https://x.com/dotBots_ai/status/2130111348025807293
- Prizes are sent in USDT from the team Safe within 7 business days of the announcement.
- Play: https://play.dotbots.app/play

## Supply

- Max supply 2,222: 2,122 public + 100 team reserve (constants).
- One bot per .ai Agent ID. The bot carries its Agent ID name. Art and metadata are generated on-chain.
- Mint and fusion can only be called by a wallet (no contracts).

## Owner and permissions

Owner of all three contracts: Safe multisig 0xA9c76FeEcdA249BbE14d3a330a3739821f69d910 (2 of 3 signers). Ownership changes use a two-step transfer.

Safe multisig (the owner):

- Safe v1.4.1 at 0xA9c76FeEcdA249BbE14d3a330a3739821f69d910 on BNB Smart Chain.
- 3 signers, 2 signatures needed for every owner action. No single key can act alone.
- No Safe modules and no transaction guard are enabled, so nothing can bypass the 2 of 3 rule.
- Every Safe transaction and its signatures are public on chain.

dotBots:

| Function | Who | What it can do |
|---|---|---|
| setMintOpen | Owner | Open or close minting |
| setFusionOpen | Owner | Open or close fusion |
| setPrices | Owner | Set mint and fusion prices in USD; each price must be above 0 and at most $10 (constant) |
| teamMint | Owner | Mint from the 100-bot team reserve only; the reserve is fully used |
| assignGift | Owner | Assign an unnamed team bot to an Agent ID holder, or cancel it; the holder claims it with claimGift |
| setTreasury | Owner | Change the treasury address (also the royalty receiver) |
| transferOwnership / renounceOwnership | Owner | Move or give up ownership |
| withdraw | Anyone | Sends withdrawable funds to the treasury only |

- Royalty (ERC-2981): 5%, receiver = treasury.
- No pause, no upgrade, no metadata or art setter, no way to move holders' bots.

Market v2:

| Function | Who | What it can do |
|---|---|---|
| pause / unpause | Owner | Stop new listings, price changes, sales and offers; cancel, refunds and withdraw always work |
| setFee | Owner | Market fee, at most 5% (constant) |
| setFeeRecipient | Owner | Change the fee receiver |
| returnUnlisted | Owner | Send out a dotBot that reached the market by plain transfer (never listed), to an address the owner sets; listed bots cannot be touched |
| returnForeignNft | Owner | Send out another collection's NFT that reached the market by mistake, to an address the owner sets |

- The owner can never move a listed bot or touch BNB held for buyers and sellers. No proxy.
- renounceOwnership is disabled on Market v2.

Items v1.5 (in-game items, ERC-1155):

| Function | Who | What it can do |
|---|---|---|
| createItem | Owner | Add a new item id with a fixed max supply (hard cap 1,000,000 per id); supply can never change later |
| setItemURI | Owner | Fix an item's metadata link, only until the first one of that id exists; then frozen |
| setMinter | Owner | Set or remove the game server key allowed to mint rewards (currently none set) |
| setDailyMintCap | Owner | Daily limit for the minter across all ids, at most 10,000 (constant) |
| mint | Minter only | Mint reward items within each id's max supply and the daily cap; never sale-only ids |
| setSalePrice | Owner | USD price of an item in the team's primary sale, at most $1,000 per item (constant); 0 takes it off sale |
| setSaleWindow | Owner | Start and end time of an item's sale; a closed window never reopens |
| setPayToken | Owner | Allow or remove a USD stablecoin for payment |
| setMaxPriceAge | Owner | How old the Chainlink BNB/USD price may be, between 60 seconds and 1 day (constants) |
| allowSale / setSaleOnly / setUseOnly | Owner | One-way flags for how an id may be created or used; set before any of that id exists where the source says so |
| lockFusion / banFusion | Owner | One-way: exclude an id from fusion |
| setRecipe / setFuseFee | Owner | Fusion recipe and fee, fee at most $10 (constant) |
| setUsable | Owner | Turn on or off whether holders can use (burn) an id |
| pause / unpause | Owner | Stop sales, mint, fusion, use, new listings, price changes and buying; cancel and withdraw always work |
| setFee | Owner | Item market fee, at most 5% (constant) |
| setFeeRecipient | Owner | Change who receives sale and fee payments |
| migrateMint / closeMigration | Owner | One-time re-issue of v1.4.1 balances 1:1; closed for good on chain, so it can no longer be called |
| transferOwnership | Owner | Two-step ownership transfer |
| withdraw | Anyone | Pull your own payment that could not be sent automatically |

- The Chainlink price feed and the Agent ID registry are fixed at deploy and cannot be changed.
- The Agent ID registry is only read by a view function (hasAgentId); Items v1.5 has no Agent ID check on buying, selling or using items.
- The owner cannot move holders' items or items listed by sellers. No proxy, no upgrade.
- renounceOwnership is disabled on Items v1.5.

## Payments

Mint payments are split by fixed constants in the contract source, which no one can change after deployment. dotBots pays no yield, dividend or return of any kind. Nothing here is investment advice.

How each mint payment is divided is written in src/DotBots.sol; this README does not restate it. No yield and no return is promised to anyone.

## Risk warning

NFTs, in-game items and crypto are risky. Prices can go to zero. Every transaction is signed in your own wallet; check it before you confirm. dotBots never asks for your seed phrase, private key or a QR pairing.

dotBots is an independent project built on BNB Chain. It is not run or endorsed by Binance or BNB Chain.
