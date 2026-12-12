# Weephole contracts

The Solidity contracts behind [Weephole](https://weephole.run), which runs on Robinhood Chain. On Robinhood Chain
(chain ID 4663): the registry that records released scans of verified projects, the Pro pass and the contract that
takes Review payments, both paid in ETH, and the router for trades on a Pons launch curve. On Elysium (chain ID 99901):
a second registry, where a project whose contract lives on Elysium is recorded as well, the Pro pass and the Review
contract for paying in HYPE, the other direct way, and the HYPE/USD feed they read.

Every contract in this repository is the source of a deployed contract, and every deployed contract can be rebuilt
from it byte for byte (see [Reproduce the deployment](#reproduce-the-deployment)).

## Deployed on Robinhood Chain

Released scans of verified projects are recorded on Robinhood Chain, and Pro passes and Review packages are paid in ETH
there.

| Contract | Address | Role |
| :--- | :--- | :--- |
| `WeepholeRegistry` | [`0xf316597654286C39dC880270360bBd20710c7976`](https://robinhoodchain.blockscout.com/address/0xf316597654286C39dC880270360bBd20710c7976) | One record per released scan of a verified project: its two scores, the share of the project read, a hash of the input, a hash of the public card, the scanner version and the scan time. Holds no funds |
| `WeepholePass` | [`0xd67857cd2f52114820B7B49966032785320134e3`](https://robinhoodchain.blockscout.com/address/0xd67857cd2f52114820B7B49966032785320134e3) | Sells Weephole Pro in 30 day passes for a USD price paid in ETH at the Chainlink ETH/USD rate. Each payment goes to the treasury in the same call, so the contract holds no ETH |
| `WeepholeReview` | [`0xC75170A8b3c89d5ad3Dd9BAA0eB0449A3b2F9B4f`](https://robinhoodchain.blockscout.com/address/0xC75170A8b3c89d5ad3Dd9BAA0eB0449A3b2F9B4f) | Takes the payment of a Review order: Token Review $49, Project Review $149, Protocol Review $399, paid in ETH at the Chainlink ETH/USD rate. Each payment goes to the treasury in the same call, so the contract holds no ETH |
| `WeepholeRouter` | [`0xCC9F7f80BFC26e67ae59EC6667d161b9aeCaBEBe`](https://robinhoodchain.blockscout.com/address/0xCC9F7f80BFC26e67ae59EC6667d161b9aeCaBEBe) | Buys and sells a coin on its Pons launch curve for the caller and sends the Weephole fee in ETH to the treasury in the same call: 0.5%, or 0.3% for a Pro holder. Both rates, the treasury and the pass are fixed at deployment; it has no owner and holds nothing between trades |

The pass and the Review contract read the Chainlink ETH/USD feed on Robinhood Chain,
[`0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9`](https://robinhoodchain.blockscout.com/address/0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9)
(8 decimals). Payments and router fees go to the treasury
[`0xFD55BEE222b01A1bf3De761973f730561a01730C`](https://robinhoodchain.blockscout.com/address/0xFD55BEE222b01A1bf3De761973f730561a01730C).
The registry's attester, the address that writes records, is
[`0x28b68c242f26d559893b49A9a3982cac3da19549`](https://robinhoodchain.blockscout.com/address/0x28b68c242f26d559893b49A9a3982cac3da19549).

## Deployed on Elysium

A project whose contract lives on Elysium is recorded in the Elysium registry too, by the same attester. Pro passes and
Review packages can be paid in HYPE there, the other direct way besides ETH on Robinhood Chain.

| Contract | Address | Role |
| :--- | :--- | :--- |
| `WeepholeRegistry` | [`0x9c8c11d21C73aCB373AdbC57B7f8429b3b477f04`](https://elysium.kinetiq.xyz/address/0x9c8c11d21C73aCB373AdbC57B7f8429b3b477f04) | The same registry contract, built from the same source: one record per released scan of a verified project whose contract lives on Elysium |
| `WeepholePass` | [`0x23076B109fB4657B2023805ac77D3c09C2936526`](https://elysium.kinetiq.xyz/address/0x23076B109fB4657B2023805ac77D3c09C2936526) | The same pass contract: Weephole Pro in 30 day passes for a USD price paid in HYPE at the rate `WeepholeFeed` gives. Each payment goes to the treasury in the same call, so the contract holds no HYPE |
| `WeepholeReview` | [`0xb2B96dEEb0C406A9c4d2ac79841DC81FAf2914E3`](https://elysium.kinetiq.xyz/address/0xb2B96dEEb0C406A9c4d2ac79841DC81FAf2914E3) | The same Review contract: the three packages paid in HYPE at the rate `WeepholeFeed` gives. Each payment goes to the treasury in the same call, so the contract holds no HYPE |
| `WeepholeFeed` | [`0xd67857cd2f52114820B7B49966032785320134e3`](https://elysium.kinetiq.xyz/address/0xd67857cd2f52114820B7B49966032785320134e3) | The HYPE/USD price both contracts read, with 8 decimals, in the Chainlink AggregatorV3 shape. A keeper writes the HyperCore oracle price of HYPE into it |

Payments go to the same treasury
[`0xFD55BEE222b01A1bf3De761973f730561a01730C`](https://elysium.kinetiq.xyz/address/0xFD55BEE222b01A1bf3De761973f730561a01730C).
The feed's keeper is
[`0x4E0fd8E14403b573270B36e5ab2EdfF6F683Ba21`](https://elysium.kinetiq.xyz/address/0x4E0fd8E14403b573270B36e5ab2EdfF6F683Ba21).

## WeepholePass

| Read or call | What it does |
| :--- | :--- |
| `priceUsd8()` | The price of one pass in USD with 8 decimals: `1500000000` is $15 |
| `quote(periods)` | What a purchase of `periods` passes costs now, in wei of the chain's coin (HYPE on Elysium, ETH on Robinhood Chain), rounded up |
| `buy(beneficiary, periods, maxWei)` | Pays for `periods` passes of 30 days each (1 to 12) for `beneficiary`. Reverts when the cost passed `maxWei`, and returns any coin sent above the cost |
| `expiry(account)` | When the account's Pro time ends, in unix seconds |
| `isPro(account)` | Whether that time is still running |

A purchase adds its days after the time already running, or from now when none is. Every purchase emits
`PassBought(payer, beneficiary, periods, costWei, ethUsd, newExpiry)`. The names stay the same on both chains: on
Elysium `ethUsdFeed()` is `WeepholeFeed` and `ethUsd` is the HYPE/USD price it gave.

## WeepholeReview

| Read or call | What it does |
| :--- | :--- |
| `priceUsd8(packageId)` | The price of a package in USD with 8 decimals: `1` Token Review, `2` Project Review, `3` Protocol Review |
| `quote(packageId)` | What that package costs now, in wei of the chain's coin (ETH on Robinhood Chain, HYPE on Elysium), rounded up |
| `pay(orderId, packageId, maxWei)` | Pays an order once. `orderId` is the id Weephole gives the order. Reverts when the cost passed `maxWei`, and returns any coin sent above the cost |
| `paymentOf(orderId)` | The payment of an order: `payer`, `packageId`, `paidAt`, `costWei` and `priceUsd8`. `payer` is zero while it is unpaid |

Every payment emits `ReviewPaid(orderId, payer, packageId, costWei, priceUsd8, usdPrice)`. Weephole reads
`paymentOf(orderId)` to start the review. `usdFeed()` is the Chainlink ETH/USD feed on Robinhood Chain and
`WeepholeFeed` on Elysium.

## WeepholeRouter

| Read or call | What it does |
| :--- | :--- |
| `feeBpsOf(account)` | The fee rate `account` pays now, in basis points, and whether it is the Pro rate: `50` (0.5%), or `30` (0.3%) while `pass.isPro(account)` is true |
| `buy(curve, token, minTokensOut, recipient, deadline)` | Buys `token` from its launch curve with the ETH sent. The fee comes off the ETH first, the rest goes to the curve, and the curve sends the coins straight to `recipient`. ETH the curve does not use, and the fee on that part, go back to the caller. Reverts below `minTokensOut` or after `deadline` |
| `sell(curve, token, tokensIn, minEthOut, recipient, deadline)` | Sells exactly `tokensIn` of `token` (approved to the router) to its launch curve. The fee comes off the ETH the curve pays, and the rest goes to `recipient`. Reverts below `minEthOut` or after `deadline` |
| `treasury()` · `pass()` · `feeBps()` · `proFeeBps()` | The values fixed at deployment |
| `sweep()` · `sweepToken(token)` | Send ETH or a token that reached the router outside a trade to the treasury. Open to anyone, and never during a trade |

Every trade emits `Bought(payer, token, recipient, curve, ethSpent, fee, tokensOut, pro)` or
`Sold(seller, token, recipient, curve, tokensIn, ethOut, fee, pro)`, with amounts measured from balances.

## WeepholeFeed

| Read | What it returns |
| :--- | :--- |
| `latestRoundData()` | `roundId`, `answer` (HYPE in USD with 8 decimals), `startedAt`, `updatedAt` and `answeredInRound`, as a Chainlink feed answers |
| `decimals()` · `description()` | `8` and `HYPE / USD` |
| `keeper()` | The address that writes the price |

The Elysium pass and Review contract take an answer only while it is fresher than 26 hours.

## WeepholeRegistry

| Read | What it returns |
| :--- | :--- |
| `latest(projectId)` | The newest record of a project and its id. `projectId` is a keccak256 hash of the project's Weephole id |
| `get(id)` | One record by id |
| `count()` | How many records exist |
| `attester()` | The address that writes records |

A record holds `projectId`, `subjectHash` (the repository commit, site hash or contract hash read), `reportHash`
(sha256 of the canonical public card JSON), `securityScore` and `repoScore` (0 to 100; `repoScore` is 255 when the
project has no repository), `coverageBps` (the share of the project read, 0 to 10000), `scannerVersion`, `scanTime`
and `attestedAt`. The scores, hashes and times of a stored record are never rewritten, and each new record of a
project must come from a later scan than the one before it.

## Build and test

Needs [Foundry](https://book.getfoundry.sh).

```bash
git clone --recurse-submodules https://github.com/weephole/contracts
cd contracts
forge build
forge test                                   # 171 tests: unit, fuzz and invariants
FOUNDRY_PROFILE=fork forge test              # 4 tests against Robinhood Chain and the live ETH/USD feed
```

The invariant suites check, among others, that the pass never holds ETH beyond a forced send, that the treasury and
the payer move by exactly the cost, that a quote rounds up by at most one wei, that an expiry never goes back, that
registry records stay as written, that every Review payment reaches the treasury and each order is paid once, and that
the router holds nothing after a trade, charges no more than its rate and leaves everyone but the trader untouched.

## Reproduce the deployment

`deployed/` holds the compiler metadata of each deployed contract, exactly as its bytecode commits to it.
`script/reproduce.mjs` compiles the sources that metadata names, from this repository, with the same settings and
solc 0.8.30, then compares the result with the code at each address:

```bash
node script/reproduce.mjs              # needs Node 18 and solc 0.8.30 (installed by `forge build`, or set SOLC)
```

```
same metadata   WeepholeFeed (src/WeepholeFeed.sol, 4 sources)
    same code   0xd67857cd2f52114820B7B49966032785320134e3  1597 bytes  Elysium
same metadata   WeepholePass (src/WeepholePass.sol, 6 sources)
    same code   0xd67857cd2f52114820B7B49966032785320134e3  3568 bytes  Robinhood Chain
    same code   0x23076B109fB4657B2023805ac77D3c09C2936526  3568 bytes  Elysium
same metadata   WeepholeRegistry (src/WeepholeRegistry.sol, 4 sources)
    same code   0xf316597654286C39dC880270360bBd20710c7976  3988 bytes  Robinhood Chain
    same code   0x9c8c11d21C73aCB373AdbC57B7f8429b3b477f04  3988 bytes  Elysium
same metadata   WeepholeReview (src/WeepholeReview.sol, 6 sources)
    same code   0xC75170A8b3c89d5ad3Dd9BAA0eB0449A3b2F9B4f  4060 bytes  Robinhood Chain
    same code   0xb2B96dEEb0C406A9c4d2ac79841DC81FAf2914E3  4060 bytes  Elysium
same metadata   WeepholeRouter (src/WeepholeRouter.sol, 9 sources)
    same code   0xCC9F7f80BFC26e67ae59EC6667d161b9aeCaBEBe  4827 bytes  Robinhood Chain

Every deployed contract rebuilds from this repository.
```

Matching metadata proves each source file is the one deployed; matching code (apart from the immutables set in each
constructor) proves the bytecode. The metadata records the remappings of the machine that built the release, which is
why the exact rebuild goes through solc's standard JSON input rather than `forge build`. `forge build` here gives the
same runtime code with a different metadata hash. The two passes, the two registries and the two Review contracts each
come from one metadata file: they are the same build, with their own constructor values. `ROBINHOOD_RPC_URL` and
`ELYSIUM_RPC_URL` point the script at other RPCs, and `--offline` compares the metadata only.

## Layout

| Path | Contents |
| :--- | :--- |
| `src/` | The deployed contracts |
| `lib/openzeppelin-contracts/` | The OpenZeppelin Contracts 5.6.1 files the contracts and their tests import, verbatim, at the paths the deployed metadata names |
| `lib/forge-std` | Foundry's test library, 1.17.0 (submodule, tests only) |
| `test/` | Unit, invariant and fork tests |
| `deployed/` | Addresses per chain and the deployed compiler metadata |
| `script/reproduce.mjs` | The byte-for-byte rebuild |

## Related

- [interfaces](https://github.com/weephole/interfaces): ABIs and addresses
- [docs](https://github.com/weephole/docs): how the Weephole score works
- [verify](https://github.com/weephole/verify): checks the live deployment against these sources from your own machine

## License

MIT
