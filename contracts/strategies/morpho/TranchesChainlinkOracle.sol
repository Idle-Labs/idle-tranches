
// SPDX-License-Identifier: MIT
pragma solidity 0.8.10;

import {IdleCDOEpochVariant} from "../../IdleCDOEpochVariant.sol";
import {IdleCDOTranche} from "../../IdleCDOTranche.sol";
import {IdleCreditVault} from "../idle/IdleCreditVault.sol";
import "../../interfaces/IERC20Detailed.sol";
import "../../interfaces/morpho/IAggregatorV3Minimal.sol";

/// @notice Morpho base feed for an epoch Credit Vault tranche, denominated in the vault's underlying token.
contract TranchesChainlinkOracle is IAggregatorV3Minimal {
  /// @notice Fixed-point scale of `discount`, 1e18 = 100%
  uint256 public constant DISCOUNT_SCALE = 1e18;

  /// @notice Thrown when the discount is greater than 100%
  error DiscountTooHigh();

  /// @notice The Credit Vault has recorded a default and has not finalized recovery.
  error DefaultRecoveryPending();

  address immutable public collateralToken;
  address immutable public loanToken;
  uint256 immutable public loanTokenDecimals;
  IdleCDOEpochVariant immutable public cdo;
  /// @notice Discount applied to the tranche virtualPrice, scaled by DISCOUNT_SCALE (5e16 = 5%)
  uint256 immutable public discount;
  string public description = "Idle Tranches exchange rate";

  /// @notice Deploys the adapter for `_trancheToken` with a fixed, non-upgradable discount
  /// @param _trancheToken Tranche token to price
  /// @param _discount Discount applied to the virtualPrice, scaled by 1e18 (0 = no discount, 1e18 = 100%)
  constructor(address _trancheToken, uint256 _discount) {
    if (_discount > DISCOUNT_SCALE) {
      revert DiscountTooHigh();
    }
    collateralToken = _trancheToken;
    cdo = IdleCDOEpochVariant(IdleCDOTranche(_trancheToken).minter());
    loanToken = cdo.token();
    loanTokenDecimals = IERC20Detailed(loanToken).decimals();
    discount = _discount;
  }

  function decimals() external view returns (uint8) {
    // decimals of the virtualPrice are equal to decimals of the loanToken
    return uint8(loanTokenDecimals);
  }

  /// @notice Quotes the tranche's virtual price in underlying units, less the fixed discount, rounded down.
  /// @dev A healthy vault quotes normally, including during an epoch pause. After a recorded borrower default,
  /// quotes revert until the strategy finalizes recovery. An unreadable required status getter also reverts the quote.
  /// During that interval Morpho Blue blocks new borrowing, liquidations and collateral withdrawals for accounts
  /// with debt. Interest accrues, borrowers can repay, and debt-free accounts can withdraw their collateral.
  /// The CDO stays defaulted after finalization. Quotes resume at the discounted recovery-adjusted price,
  /// including zero for a total loss.
  function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
    if (cdo.defaulted() && !IdleCreditVault(cdo.strategy()).defaultRecoveryFinalized()) revert DefaultRecoveryPending();
    uint256 price = cdo.virtualPrice(collateralToken);
    return (0, int256(price * (DISCOUNT_SCALE - discount) / DISCOUNT_SCALE), 0, 0, 0);
  }
}
