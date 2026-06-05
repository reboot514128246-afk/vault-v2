# [HIGH] Hidden Interest in Adapters Enables Evasion of Management Fees and Share Price Manipulation

## Vulnerable Code
`src/adapters/MorphoMarketV1AdapterV2.sol:278` — `realAssets()`
`src/adapters/MorphoVaultV1Adapter.sol:109` — `realAssets()`

## Root Cause
The `realAssets()` function in both the `MorphoMarketV1AdapterV2` and `MorphoVaultV1Adapter` excludes assets held in markets or vaults where the `VaultV2` internal `allocation` is currently zero.

In `MorphoMarketV1AdapterV2`, markets are removed from the `marketIds` tracking list when their `expectedSupplyAssets` rounds down to zero (e.g., after a full deallocation of principal). However, "dust" shares often remain due to rounding in Morpho Blue. In `MorphoVaultV1Adapter`, the function explicitly returns `0` if `allocation() == 0`, regardless of the actual shares held by the adapter.

Any interest accrued on these "hidden" shares is ignored by the `VaultV2.totalAssets()` calculation until the market is re-added or the allocation is made non-zero.

## Impact
1.  **Management Fee Evasion:** `VaultV2` calculates management fees based on `newTotalAssets` (which is derived from `realAssets()`). By keeping interest "hidden" in adapters with zero allocation, an allocator can significantly reduce the `totalAssets` reported to the vault, thereby evading management fees that should have been paid on those assets.
2.  **Share Price Manipulation:** A malicious or compromised allocator can "reveal" large amounts of hidden interest by calling `allocate(0)` for a market that has been ignored. This causes an instantaneous jump in the reported `realAssets()`. While the vault's `maxRate` mechanism caps the recognition of this growth, the reveal still allows for opportunistic deposits just before the share price is allowed to rise, effectively stealing value from existing long-term depositors.
3.  **Revenue Loss:** The protocol/curator loses management and performance fees on all hidden interest.

## Attack Path
1. An allocator deallocates all principal from a high-interest market, but leaves dust shares (e.g., 1 wei of share).
2. The market is removed from the adapter's `marketIds` list because its asset value rounds to zero.
3. Massive interest accrues on the market. The adapter's shares become worth a significant amount of assets, but `realAssets()` continues to return `0` for this market.
4. The allocator keeps the market hidden for months, during which no management fees are paid on these assets.
5. The allocator (or an accomplice) deposits assets into the vault at the current undervalued share price.
6. The allocator calls `allocate(0)`, re-adding the market to `marketIds`.
7. The vault begins recognizing the accrued interest (up to the `maxRate`), and the allocator profits from the share price increase.

## PoC
The PoC in `test/HiddenInterestMarketPoC.t.sol` confirms that markets are removed from tracking when assets round to zero, even if shares remain. It demonstrates that interest growth on these shares is ignored by `totalAssets()` until a subsequent `allocate(0)` call re-adds the market to the tracking list.

## Fix
Ensure that `realAssets()` accounts for all assets held by the adapter, regardless of the vault's internal `allocation` state.
1. In `MorphoMarketV1AdapterV2`, a market should only be removed from `marketIds` if `supplyShares[marketId] == 0`.
2. In `MorphoVaultV1Adapter`, remove the `allocation() != 0` check in `realAssets()` and always return the value of the shares held in the underlying vault.

## Status
CONFIRMED
