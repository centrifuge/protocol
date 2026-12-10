Out-of-scope list for the Vault Development Kit (VDK: `src/vaults` and the share token hook's role checks for vault actions in `src/token/hooks`), the vaults v2 redesign, for audits, reviews and the bug bounty on the release that carries it. It states the assumptions a finding may rely on, and complements, without restating, [`src/vaults/SPECIFICATION.md`](../../../src/vaults/SPECIFICATION.md) (the normative behaviour, one row per property) and [`src/vaults/README.md`](../../../src/vaults/README.md) (the design).

This file is an extension of [`cantina-bug-bounty.md`](cantina-bug-bounty.md), the protocol-wide list, and is read together with it. It lists only what that list does not already cover: nothing here narrows it, and what it excludes (trusted pool managers, late or reordered messages, gas accounting, adapter sets, subsidy spam, decimals, router value and custody, and the rest) applies to the VDK in full.

A finding that needs a trusted party or a pool-chosen component to misbehave is out of scope, unless it breaks one of the isolation and bounding guarantees listed under [What stays in scope even when a component misbehaves](#what-stays-in-scope-even-when-a-component-misbehaves). Everything under [Out of scope](#out-of-scope) is accepted risk by design.

## What stays in scope even when a component misbehaves

The trust model has a few guarantees that hold whatever a pool chose. These are in scope, because they are what keeps one pool's choices from reaching anyone else:

- A pool-chosen component, or a pool's manager, cannot move or lock **another pool's** funds, nor corrupt state keyed to another pool or vault (SPECIFICATION, `CrossPoolIsolation`).
- A misbehaving component cannot take **protocol-level** resources: a ward, the shared singletons' state for other pools, or Root.
- The bounds the code claims to enforce hold: a fee is strictly below the amount on `deposit` and `redeem` (on `mint` and `withdraw` the vault does not bound a policy's fee), a request id belongs to its vault, a callback is accepted only from the pool's request manager.
- An **untrusted** party (investor, operator, keeper, relayer, anyone transferring a request or calling a permissionless function) cannot extract value, lock funds, or corrupt ledgers when the pool's components are honest.
- The shipped implementations (`PerInvestorPolicy`, `PerRequestPolicy`, `PerPeriodPolicy`, `ReserveInstantPolicy`, `SpokeOracle`, `VaultLiquidityRoute`, `BasinLiquidityRoute`, `OrderBook`, `FeeRequestManager`, `VaultRequestRouter`) are correct against their own interfaces and spec rows, under their documented configuration.

## Out of scope

### The specification and the standards

- Properties the specification records as non-guarantees (rows marked `n`) and the configurations its "Deployment constraints" section requires of a pool are out of scope, unless a report shows harm beyond what the row states.
- The deployment constraints rule out a share class whose registrar lacks `authTransferFrom`, an instant lane run without a price-freshness bound (`maxAge`) and a skew bound (`maxSkew`), and a shared liquidity route whose venue liquidity is not partitioned between pools.
- The deviations from ERC-4626, ERC-7540, ERC-7575 and ERC-8161 that the specification lists are out of scope, so integrators must not rely on `max*`, previews, `claimable*Request`, `totalAssets` or the share token's ERC-7575 pointer beyond what it states.
- Design issues in a draft standard itself (ERC-8161), and ambiguities in ERC-4626, ERC-7540 or ERC-7575 where the specification records the choice made.

### Pool-chosen components

A pool chooses its request policy, instant policy, liquidity route, oracle, settlement observer, the share token's hook and the OrderBook's request observer, and the stack calls them plainly: no gas caps, no fallback values, no ceilings over their answers (SPECIFICATION, "Trust in pool-chosen components"). A component that reverts, burns gas, returns wrong or hostile values, re-enters the vault, mutates state or blocks settlement or claims harms that pool's own users only. These are **not** findings:

- A custom or buggy policy, route, oracle or observer, including one that reverts forever, returns inflated capacity, leaves requests unflushable, returns a negative fee that names an investor as the rebate source, or returns a rebate larger than the amount it tops up.
- A share token hook that is swapped or misconfigured and blocks claims or transfers.
- Reentrancy from any of those components, including mid-callback reentrancy from the observer, a route's `forward`, or a token hook.
- `VaultPlugins` in a `DeployAndLink` payload that are not the canonical singletons, against which the controls are the hub policy delay and the sentinels.
- A vault left unusable by the pool's choice of components, since policies are fixed at construction.

A component of one pool that harms another pool or the protocol is in scope.

### Pool managers, pool configuration and hub inputs

Pool managers are trusted within their own pool, as `cantina-bug-bounty.md` states. In the VDK that includes:

- Fills, partial fills and cancellations of orders at prices and fees the manager chooses within the bounds `StdHubPolicy` enforces, with fill amounts, prices, net and gross amounts, rebates and cancellations as the manager's inputs, so a fill that over-issues, misprices or settles against cash the escrow does not hold is a manager or policy error.
- A settlement that reserves more than the escrow holds, which leaves withdrawals, instant redemptions and deposit cancellations on that holding reverting until the pool tops up the escrow or approves the pending deposits.
- A feeder the pool appointed on a holding's valuation, where `StdHubPolicy`'s `oracleValuation` names that valuation, moving the asset price that the policy's fill band compares against without the policy's delay, so the band follows it.
- Changing instant terms (fees, retained fees, reserve cap, allowlists), the fee manager's fee, routes, limits, the oracle's pause and its pausers, the router's extra gas, or the share token's hook through the Envoy.
- The values a pool configures, which are its own responsibility whatever bounds they were meant to give: fees, capacities, reserve targets, windows, notice periods, the fold horizon, allowlists, route lists, credit lines and, for a pool that deploys its own oracle, its `maxAge` and `maxSkew` (the canonical `SpokeOracle` is shared, with both fixed at deployment), including values of zero or `type(uint128).max` that switch a bound off.
- A pauser the pool names on `SpokeOracle` closing the pool's instant lane on that chain at any time, and again after every unpause until the pool removes it, which waits out the hub policy's delay, since pausers are the pool's trusted parties.
- Raising a fee, or pausing, immediately before an investor's transaction.
- Linking, unlinking, granting or revoking the spoke manager role, and moving the pool's own assets through the balance sheet.
- Freezing or de-membering investors of the pool's own share class.

Findings are in scope when a manager can exceed those powers (reach another pool, bypass `StdHubPolicy`'s classification, escape a bound the contract states).

### Assets

Assets are assumed to be plain ERC-20s: non-rebasing, no transfer fee, no transfer hooks or callbacks, not pausable or blocklistable (SPECIFICATION, the asset rows). A vault notes the requested amount and accounts before it pulls on the instant paths, so asset onboarding has to rule such tokens out. ERC-6909 and ERC-721 assets are unsupported. Behaviour with any other token is out of scope.

### Third-party venues and shared singletons

- The solvency, behaviour and withdrawal terms of Basin, of an underlying vault behind `VaultLiquidityRoute`, or of any other venue a route points at, beyond how the route measures delivery and books the result. That includes an underlying's share token hook or instant policy refusing the route's release or exit, which reverts the draw and is out of scope even though that component belongs to another pool.
- The liquidity, fees, prices and credit of a venue are the routing pool's risk, bounded by its position in it, and a draw that cannot be met reverts.
- Loss of funds a route has already drawn or deployed into a venue, and the Basin liquidity provider's own key management.
- A top vault's holders can redeem at its own price after the underlying's price falls and before the top price follows, and the underlying's exit fee falls on the routing pool.
- The hub books a Basin draw as a liability only once the pool initializes the vault's liability holding, and the surplus a venue returns beyond a draw is a donation to the escrow.
- `VaultLiquidityRoute`, the oracle and the shipped hooks are one contract per network, and a `BasinLiquidityRoute` one per venue and liquidity provider, each serving every pool that uses it, so what one pool grants them reaches every pool that uses them.
- An underlying pool consents to each routing vault by name, but a venue's liquidity is not reserved per vault, so every vault enabled on one route draws on the same venue.
- A route draw releases the token the registry names as the underlying's share token, which the underlying pool's registrar chooses, so once a pool routes into an underlying whose registrar names a token outside the registry, such as a retired share token, a draw can release the routing pool's holding of that token, which is out of scope even though the token reaches another pool's vault, since the routing pool chose that underlying and which foreign tokens are safe to hold is its own judgement.
- An underlying whose share token is also its asset, which only that pool's manager or registrar can set up, counts in the route's `available` while every draw that releases its shares reverts, so the routing pool's instant exits above its escrow balance revert until it removes the route; a draw paid from a claim the route holds there releases nothing and delivers normally, and nothing is misbooked. This is out of scope even though the setup belongs to another pool, since the routing pool chose that underlying.

### Economics and market behaviour

- Arbitrage of the instant lane against a stale or jumped price where the pool chose a small or zero spread, and whatever a trader gains from the gap while the spoke price lags, whatever spread the pool quotes, are out of scope: the instant lane trades at the price the oracle last notified, within `maxAge` and `maxSkew`, and an asynchronous fill uses the hub's price.
- A round-trip spread offsets the gain from a lagging spoke price only when both legs are instant, so an instant deposit followed by an asynchronous redemption pays the instant entry fee and any fee on the asynchronous fill but not the instant exit fee, exits at the hub's price, and leaves the existing holders to absorb the difference.
- Cash that a manager sends to the escrow to fund an asynchronous redemption counts as available balance until its settlement callback reserves it, so instant redeemers can take it first.
- A change to the escrow balance while a liquidity route draws, from code the draw runs (another pool's share token hook or venue): a failed settlement retried through `Gateway.retry`, whose callbacks take no lock, or an instant deposit into a sibling vault on the same share class and asset. The draw was sized before it, so the route draws more than the shortfall. The excess stays in the escrow, at whatever the route charges for that liquidity: an underlying's exit fee, or a Basin draw the pool owes and that holds its `Limit` headroom until a manager repays it.
- A failed message retried through `Gateway.retry`, or a `QueueManager.sync`, from code a call runs (another pool's hook or venue) counts as a delayed message when the call's outcome matches some serial order of the call and the retry or sync, such as the call finishing on the state it read before, as when a retried unlink, oracle pause, allowlist removal, fee, price, consent or manager change lands mid-call. It is in scope only when no serial order gives that outcome, such as state read inconsistently within the call or a snapshot published from half-applied books, except what the specification records as `n` rows (a sync during a route draw publishing the underlying's exit fee over the full supply).
- Front-running, sandwiching and other MEV against price updates, fills or configuration changes.
- Bank-run dynamics, escrow or venue illiquidity, and the choice of capacity limits.
- Griefing that costs the attacker more than the victim, or only the attacker's own pool.
- An actor the pool did not choose can add state only for itself, at the cost of its own gas, and the cost to a victim is out of scope when one further call leaves the victim whole, such as a one-wei request that costs the pool a cross-chain message, since the issuer constrains who can request and how much through the share token's hook, an allowlist or the request policy.
- Temporary reverts that a manager or governance action clears without the cooperation of the actor who caused them are delay and not loss, such as a claim that a hook refuses, a refund claim that an amount-limiting hook refuses while the oracle is paused, or an instant trade that a paused oracle refuses, until the pool acts.

### Rounding and dust

A vault accounts for settlements in the vault's favour, and the remainders stay in the system. That means up to one unit per contributor of a shared bucket per settlement, a slice whose counter-unit floors to zero, redemption dust, the one-unit drift between a vault's counter amounts that follows, and `max*` views at a capacity of a few units. A request transfer that merges positions in one bucket moves those remainders to the recipient, a few units past a position cap only where shares have few decimals. A route draw rounds the underlying's shares up, so with a low-decimal underlying each small instant exit through the route burns up to one whole underlying share. `StdHubPolicy` rounds its fee bound up to admit `FeeRequestManager`'s fee, which also rounds up, so a fulfillment call may keep one whole unit beyond the configured rate, and a fill split into many calls one per call, which matters only for assets and share classes with few decimals; a cancellation's bound rounds down.

### Configuration and registration

Configuration is fixed at construction and there is no setter. A vault left linked after a replacement and a settlement that a callback cannot deliver to an unlinked vault are corrected by deploying another `variant` or by the pool relinking. An unlinked batching vault keeps its queued window until it is relinked, since the request router refuses to send it (`NotLinked`).

### The router

Vaults, hooks and policies see the router as the caller, and as an endorsed contract it passes the hook's entry and transfer roles without membership wherever the hook's flavor does not close them (`Access.Nobody`, as `depositOnly` closes transfer), so a pool that gates a lane by caller does not allowlist it. Endorsement does not exempt it from exit, burn and payout, so under a preset that gates them the router cannot redeem shares it holds or receive a redemption's assets. The router does not enforce a holder's own roles on the caller's behalf except where its interface says it does.

### Off-chain and operational dependencies

- The availability and gas policy of keepers, relayers and SDKs, since the system relies on someone calling `foldRequest` and `flushRequest`, while a call that stays permissionless and correct is in scope.
- Frontends, SDKs, indexers and subgraphs, including indexer correctness against the events.
- The accuracy of non-normative documents: `docs/vaults-policies.md`, architecture diagrams and design notes.

### Migration

- Migration from the v1 vaults and how v1 vaults interact with VDK hooks.

### Other

- `test/**`, mocks, `src-ir/`, `script/anvil`, `script/testnet`, and unchanged files under `src/` outside `src/vaults` and the VDK's changes elsewhere.
- Informational findings, gas optimisations, style, NatSpec typos, and generic "a trusted role can do X" centralisation notes, which are welcome but not eligible for a bounty.
- Stale comments in frozen code that name deleted v1 contracts.

### Specific items

* Known issue: the escrow's reservations can exceed its holding, because `Vault._reservePayout` checks a payout against the escrow's total, which counts cash a pending deposit holds, and core `Escrow.reserve` does not bound the sum.
* Sibling vaults on one (share class, asset) can reach it together (specification, "Parallel vaults on one position cannot together reserve more than the escrow holds"), and so can a single vault: an instant redemption taken while a redeem fill is in flight leaves the fill's callback reserving cash the hub holding no longer has (escrow 100 with 60 of it a pending deposit, a 40 fill in flight, a 20 instant redemption, then a 40 reservation against a total of 80).
* No claim pays out cash another reservation needs: while the reservations exceed the holding, every withdrawal of it waits, the earlier claimants' included, since `Escrow.withdraw` requires the total to cover every reservation, until the pool tops up the escrow, approves the pending deposit, or a deposit leg settles.
* On a pool spread over several networks, value can still move between holders meanwhile: a holding in deficit freezes that network's part of the NAV, so fills at a price published from the other networks misstate the pool.
* A sponsor a pool allowed on a vault's instant policy can credit any controller, the router or a fund-of-funds route included, and a pending or claimable position it credits holds that controller's instant lane in async until it is settled and claimed, as the controller's own request would.
* Sponsors are the pool's trusted parties, and nobody else can credit a controller it does not act for, except on a vault without an instant lane, where nothing routes on a pending position and any caller may credit any controller, as in v1.
* Nobody can claim on the router's behalf, so a position credited to it can stay there: a refund stays stranded, a filled deposit goes to the next caller of the router's deposit, and a cancelled redeem, possible only where the hook lets the router exit, makes every router deposit on that vault revert for good.
* Nobody can claim on a route's behalf, so a deposit-side position credited to it stays with the route, and a redeem-side claim credited to it is spent by whichever routing vault draws first.
* On a vault without an instant lane, a pushed position is claimable once it settles, through the horizon fold or the permissionless `foldRequest`.
* Without an instant lane anyone may also request for any controller, but a position the controller did not submit or fund takes a free slot only and never evicts one of theirs, so a stranger cannot push the controller's open buckets out of its horizon.
* A gift can still take the slot a closed, unsettled position would have kept, so the controller's next own request evicts that one sooner, a delay that `foldRequest` ends, and a batched gift that finds no slot waits for `foldRequest`, which also restores the claims and the `max*` views.
* The router checks the bridger role and the bridge limits against itself and not the holder, so once a pool grants the router the role, every holder can bridge through it.
* The router pulls the share token the vault reports while the spoke burns the registry's token, so a vault registered through a pool's own factory can name another pool's token.
* On a vault without an instant lane a request transfer needs nothing from its recipient, as ERC-8161 specifies, so anyone holding a pending position can move it onto any controller, a contract included.
* A transferred position takes a free slot in the recipient's horizon and never evicts one, so the recipient loses nothing, and when no slot is free a batch's settlement waits for `foldRequest`.
* The hook treats the escrow of every pool as a member of every share class in every role its flavor does not close (`Access.Nobody`), so where the transfer role is open a holder who is not a member can move a restricted token into another pool's escrow and exit through that pool's vault.
* The horizon tracks each controller's recent positions up to the vault's fold horizon, and a full horizon evicts the oldest one to make way for the controller's own request, even while it is unsettled, but never one of the controller's open buckets.
* An evicted position still counts as pending, and an unbatched one folds as it settles unless that fold is deferred (below), but a settled batch past the horizon needs a `foldRequest` before a claim sees it, so `PerPeriodPolicy`'s window buckets are the ones exposed to this.
* A cancellation credits the other side's ledger (a cancelled deposit's assets are claimed through `withdraw`, a cancelled redeem's shares through `mint`), and a batch outside a controller's horizon is credited only by `foldRequest`.
* Until someone folds a cancelled batch there, the controller's own `withdraw`/`redeem`, 2-argument or the owner's 3-argument `withdraw(assets, owner, owner)`/`redeem(shares, owner, owner)` (or the 2-argument `deposit`/`mint`, for a cancelled redeem), finds nothing claimable on that side and trades instantly, paying the spread on wallet shares (or assets) rather than claiming the refund; on a vault without an instant lane the call reverts instead.
* A controller whose positions are all gifts, such as a liquidity route, meets it from its second batch, since a gift takes only a free horizon slot.
* Calling `foldRequest` first avoids it, and the refund itself is never lost: it is credited at the fold and claimable from then on.
* Closing the other lane while a batch sits outside the horizon would also close it for every unsettled window there, which `foldRequest` cannot clear, and telling cancelled batches apart would need a record of each evicted position, which grows without bound.
* A vault's settlement callbacks need only the request manager and not a link, and the share token's hook cannot tell the vault's call from a third party's forged role check, both of which are harmless with the shipped components and recorded in the specification.
* An investor has no cancel of their own, since cancellation is order-level and the pool's.
* A request id is not unique over a vault's lifetime: `PerInvestorPolicy` reuses a retired sole-owner id, so an integrator keying a secondary market on `requestId` alone must key on the controller too.
* `VaultFactory.deploy` is permissionless, so anyone can deploy a vault for any pool at its predictable address, but it acts for no pool until that pool links it, and the registry records only vaults a pool's `DeployAndLink` registered.
* `FeeRequestManager` applies the fee in force when a fill executes and not when the request was made, and investors have no cancel of their own, so a fee change that the hub policy delays still reaches pending requests, bounded by the policy's maximum fee.
* A fill whose fee rounds its net to zero is rejected and can only be cancelled.
* A deposit's reservation is keyed by the request's id, which a sole owner's later top-ups share, so after a manager unlocks a deposit early its approval can release the cash of a top-up that is still pending.
* Known issue: `StdHubPolicy` cannot force a pool's managers through `FeeRequestManager` instead of the `OrderBook`. Its allowlist confines a caller to selectors, and `FeeRequestManager` asks the policy as the original manager with the same `managerCall` selector, so a manager who may send `managerCall` may also send a direct `OrderBook` fulfillment with its own prices and net, and one who may not cannot use the wrapper either. A per-target check (an `allowedTarget` per caller, so `OrderBook` is reachable only through `FeeRequestManager`) would close it and is not built.
* A fold that would push a `uint128` counter of the claimable ledger (`BucketLib`) past `type(uint128).max` is deferred: it changes nothing, the position stays unfolded and counts as pending, and the controller's claims and views keep working.
* While a deferred position is in the controller's horizon, `pendingDepositRequest` and `pendingRedeemRequest` for its request id net out the settled slice and no claimable view shows it, so only the controller's total pending (request id 0) counts it until a fold credits it.
* Once the ledger is claimed down, a claim credits a deferred position while it is in the controller's horizon and `foldRequest` once it has left it, and with a horizon of 1, the default except under a `PerPeriodPolicy` with a notice, the controller's next own request evicts it, so from then on only `foldRequest` credits it, an unbatched bucket's included, since its fold at settlement was the deferred one.
* A position whose sender's fold is deferred cannot be transferred until it folds (`FoldDeferred`).
* A deferral takes on the order of 256 unclaimed fills of a maximal size at ordinary share prices, fewer only when the share price sits near the D18 minimum, and a settled window pushed onto a victim under `PerPeriodPolicy` can cause it.
* A refund of a cancelled deposit's assets to a receiver other than the controller is a `RedeemClaim`, which the payout role refuses for an endorsed contract under the `ShareTokenHook` presets `HookPolicies.freelyTransferable()`, `HookPolicies.fullRestrictions()` and `HookPolicies.depositOnly()` to keep assets leaving the pool from reaching a non-member, where v1 let an endorsed router receive it.
* The controller can take such a refund to itself (`DepositRefundClaim`) and forward it.
* A request's refund goes to the controller the request named and not to the owner who funded it, so a hook whose `exit` is looser than its `transfer` lets that controller receive shares it could not have been sent.
* The shipped hooks are not affected by refunds going to the named controller, since the controller had to pass the request's bar when it was made, and a pool whose hook's `exit` is looser than its `transfer` is expected to allow no sponsors and give its vaults an instant lane, since without one any owner can push a redeem onto any controller.
* A 2-argument `deposit`, `mint`, `redeem` or `withdraw`, and a 3-argument `redeem` or `withdraw` called by the owner, is a claim while the caller has something claimable or pending on that side, and otherwise an instant trade where the vault has an instant lane.
* Once a keeper or the router has claimed for an investor, the investor's own such call therefore buys with the caller's allowance or sells wallet shares through the instant lane, and pays its fee.
* On a vault with no request policy every 3-argument `redeem` and `withdraw` is an instant trade, and a caller other than the owner spends its share allowance and burns the owner's shares, as in plain ERC-4626.
* A vault's `max*` views ask its liquidity route for capacity whenever its instant policy allows more than the escrow holds, and an exit whenever the escrow alone does not pay it, and `VaultLiquidityRoute` caps each of its reads of an underlying at `QUOTE_GAS`, a few reads per route.
* An underlying of another pool can therefore add up to a few `QUOTE_GAS` per route to the routing vault's exits and views, a cost the routing pool bounds through its route list.
* On a pool without on-chain accounting and with `StdHubPolicy`'s share-price guard off, a share-price update is immediate at any size and the fill band (`maxFulfillPriceDeviation`) compares a direct `OrderBook` fill against the price committed at that moment, so a manager can move the share price and fill against it in one multicall.
* On a pool without on-chain accounting and with the share-price guard on, the first share-price update after the policy is installed is unguarded too, so the same move and fill in one multicall goes through.
* On a pool whose share price `SimplePriceManager` sets under `StdHubPolicy`'s share-price rate guard, anyone can make a dust instant trade whose fee the pool keeps and call the permissionless `QueueManager.sync`, which commits a tiny price change and re-anchors the guard.
* After such a re-anchor, the pool's next price move under the cap is out of policy until the move divided by `thresholdPerSecond` has passed without another such sync, and an authorized price move no longer matches once such a sync lands before it is used, since the authorization covers the exact price.
* `QueueManager`'s `minDelay` limits re-anchoring syncs to one per interval, and pausing the pool's `SpokeOracle` stops them at once, after which the pool authorizes and retries.
* `SimplePriceManager` divides the pool's NAV by its issuance into `uint128`, so once the issuance falls to a few units while the NAV stays (a retained exit fee, for one), as a near-sole holder can bring about through the instant lane, the price overflows, `onUpdate` reverts and that network's accounting message waits until issuance elsewhere, a NAV journal or a new price manager clears it.
* `SimplePriceManager` prices a pool with no issuance at 1.0 whatever its NAV, so with a negative NAV and no holders the next depositor's cash covers the deficit, and the pool manager is expected to clear a deficit before the pool takes deposits again.
* A vault reads its asset's decimals and its request policy's open-bucket count, batching and transfer support once, at construction, and none of them is part of its address, so the permissionless deployer chooses when they are read and a later change in the token or the policy does not reach the vault.
* Nothing stops the pool's own escrow from being the receiver of a redemption or of a claim of assets, or the instant policy's fee recipient, so the amount stays in the escrow without being booked as a holding, and only the payer's own amount is affected until a balance-sheet manager books it with `noteDeposit`.
