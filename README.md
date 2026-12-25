# Bailo contracts

Bailo is a launchpad with bail on Robinhood Chain. A dev locks a bag of their own coin together with its creator fees, makes one daily promise, and gets the bag back one kept promise at a time.

[bailo.dev](https://bailo.dev) · [app.bailo.dev](https://app.bailo.dev) · [@bailo_rh](https://x.com/bailo_rh)

> **These contracts have not been audited by an independent party.** They have no owner, no pause and no upgrade, so a bug cannot be fixed after the fact. Read the [limits](https://app.bailo.dev/proof) before you use them.

## How a bond works

1. **Post bail.** Launch a new coin on Pons V2 through the factory in one transaction, or bring a Pons coin that already trades. The bond holds 3% to 10% of supply and receives the coin's creator fees. Up to 1 ETH of cash bail is optional.
2. **Make one promise.** Show up (sign in from the dev wallet), Buy back (at least 0.01 ETH per hearing), or Chest (at least 0.01 ETH per hearing into a locked chest).
3. **Hearings run daily at 14:00 UTC.** Anyone can call a hearing once it is due.

| At a hearing | What happens |
|---|---|
| Promise kept | One of seven parts of the bag is released to the dev, with that day's creator fees |
| Kept seven times | **Free** |
| One miss | **Warned.** That day's fees go to buying the coin back and burning it |
| Two misses in a row | **Burned.** The rest of the bag is burned, and later creator fees go to buying and burning |

Bailo takes 10% of the fees a kept hearing releases and nothing on a miss. Half of that cut can only buy and burn $BAIL once $BAIL is on bail. The other half goes to operations.

## Bringing a coin that already trades

The coin must be a Pons coin paired with ETH, with a creator tax of 3% at most, and the caller must be its creator fee recipient.

1. `approve` the bag to `BailoFactory`.
2. Call `BailoFactory.post`.
3. Make the new bond the coin's creator fee recipient on Pons.
4. Call `BailBond.begin`. The clock starts here.

Until step 4 the dev can take everything back with `callOff`.

## Deployments

Robinhood Chain, chain id 4663. The source of every contract is verified on the explorer.

| Contract | Address | Role |
|---|---|---|
| BailoFactory | [`0xc8c972EA265Ff8189Af9c625a489aea2AF8C871d`](https://robin.etherscan.io/address/0xc8c972EA265Ff8189Af9c625a489aea2AF8C871d#code) | Creates one bond per coin |
| BailBond | [`0x00644D49f5d35E80Fc3B9036a1e87b8fF9E9f531`](https://robin.etherscan.io/address/0x00644D49f5d35E80Fc3B9036a1e87b8fF9E9f531#code) | The body every bond is a copy of |
| BailoTreasury | [`0x732AC8E816b38350192B73307E323cc9503Bc12e`](https://robin.etherscan.io/address/0x732AC8E816b38350192B73307E323cc9503Bc12e#code) | Receives Bailo's cut and splits it |
| BailoLens | [`0x5678fB9E902231b556D11FBdc1D4Fad89D37bfD0`](https://robin.etherscan.io/address/0x5678fB9E902231b556D11FBdc1D4Fad89D37bfD0#code) | Read only views for pages and other sites |
| PoolTrader | [`0xbe3E29195c63314545A970Da42be3640E2cA8FF9`](https://robin.etherscan.io/address/0xbe3E29195c63314545A970Da42be3640E2cA8FF9#code) | Helper for swaps in a graduated coin's pool. Not part of a bond |

## Build and test

You need [Foundry](https://getfoundry.sh).

```bash
git clone --depth 1 --branch v1.16.2 https://github.com/foundry-rs/forge-std lib/forge-std
forge build
forge test
```

`forge test` runs the 39 local tests, including an invariant test with random actions. The other 29 run against the real launchpad on a fork and skip themselves without one. They need an archive endpoint:

```bash
export RH_RPC_URL=<archive endpoint for Robinhood Chain>
forge test --match-path 'test/fork/*' --fork-url robinhood --fork-block-number 145583725
forge test --match-path 'test/review/*' --fork-url robinhood --fork-block-number 145583725
```

## Layout

| Path | Contents |
|---|---|
| `src/` | The contracts |
| `src/interfaces/` | The parts of Pons V2 and Uniswap v4 that Bailo calls |
| `script/PoolTrader.sol` | The swap helper |
| `test/` | Local rules, invariants, fork tests and the tests of our own second review |

## License

MIT
