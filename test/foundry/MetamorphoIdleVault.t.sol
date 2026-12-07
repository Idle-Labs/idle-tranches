// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.10;

import "forge-std/Test.sol";
import {TranchesChainlinkOracle} from "../../contracts/strategies/morpho/TranchesChainlinkOracle.sol";
import {IMorphoChainlinkOracleV2} from "../../contracts/interfaces/morpho/IMorphoChainlinkOracleV2.sol";
import { DeployMetamorphoVault } from "../../forge-scripts/DeployMetamorphoVault.s.sol";

import {IIdleCDOStrategy} from "../../contracts/interfaces/IIdleCDOStrategy.sol";
import {IIdleCDO} from "../../contracts/interfaces/IIdleCDO.sol";
import {IIdleCDOEpochVariant} from "../../contracts/strategies/idle/IdleCreditVault.sol";
import {IdleCDOTranche} from "../../contracts/IdleCDOTranche.sol";
import {IERC20Detailed} from "../../contracts/interfaces/IERC20Detailed.sol";
import {IERC4626} from "../../contracts/interfaces/IERC4626.sol";

interface IKeyringWhitelist {
  function setWhitelistStatus(address entity, bool status) external;
}

contract MetamorphoIdleVault is Test, DeployMetamorphoVault {
  // @notice test tranche prices pre and post redeem
  uint256 BLOCK = 22525130;
  string constant network = 'mainnet';
  address internal constant CDO = 0xf6223C567F21E33e859ED7A045773526E9E3c2D5;
  address internal constant KEYRING = 0x6351370a1c982780Da2D8c85DfedD421F7193Fa5;

  function setUp() public {
    vm.createSelectFork(network, BLOCK);
    vm.startPrank(TL_MULTISIG);
    IKeyringWhitelist(KEYRING).setWhitelistStatus(DEPLOYER, true);
    vm.stopPrank();

    // Give LOAN_TOKEN to deployer
    deal(LOAN_TOKEN, DEPLOYER, 100 * 1e6);
    // Deposit LOAN_TOKEN in CDO with DEPLOYER
    vm.startPrank(DEPLOYER);
    IERC20Detailed(LOAN_TOKEN).approve(CDO, type(uint256).max);
    IIdleCDO(CDO).depositAA(1e6);
    vm.stopPrank();
  }

  function testMetamorphoFactoryCreation() external {
    vm.startPrank(DEPLOYER);
    _setUpMorphoVault();
    vm.stopPrank();

    // vm.prank(TL_MULTISIG);
    // IMMVault(mmVault).acceptOwnership();
    // console.log('vault.address ', address(mmVault));
    // console.log('vault.owner   ', IMMVault(mmVault).owner());
  }
}

contract TestTranchesChainlinkOracle is Test {
  uint256 internal constant SCALE = 1e18;
  uint256 internal constant ONE = 1e6;
  uint256 internal constant EIP170_LIMIT = 24576;
  uint256 internal constant FORK_BLOCK = 26_479_487;

  IIdleCDO internal oracleCdo;
  address internal trancheToken;

  /// @notice Uses the deployed FalconX USDC Credit Vault and its AA tranche.
  function setUp() public {
    vm.createSelectFork("mainnet", FORK_BLOCK);
    oracleCdo = IIdleCDO(0x433D5B175148dA32Ffe1e1A37a939E1b7e79be4d);
    trancheToken = oracleCdo.AATranche();
  }

  /// @dev Deploys the oracle with the selected discount and returns its current price.
  function _price(uint256 discount) internal returns (uint256) {
    TranchesChainlinkOracle oracle = new TranchesChainlinkOracle(trancheToken, discount);
    (, int256 answer,,,) = oracle.latestRoundData();
    return uint256(answer);
  }

  /// @dev Supplies exact prices unavailable at the pinned fork for deterministic rounding and price-change cases.
  function _mockVirtualPrice(uint256 virtualPrice) internal {
    vm.mockCall(
      address(oracleCdo),
      abi.encodeWithSelector(IIdleCDO.virtualPrice.selector, trancheToken),
      abi.encode(virtualPrice)
    );
  }

  /// @notice Constructor wires the deployed contracts and preserves the 6-decimal loan token scaling.
  function testConstructor() external {
    TranchesChainlinkOracle oracle = new TranchesChainlinkOracle(trancheToken, 5e16);
    assertEq(oracle.collateralToken(), trancheToken);
    assertEq(address(oracle.cdo()), address(oracleCdo));
    assertEq(oracle.loanToken(), oracleCdo.token());
    assertEq(oracle.loanTokenDecimals(), 6);
    assertEq(oracle.decimals(), 6);
    assertEq(oracle.discount(), 5e16);
    assertEq(oracle.DISCOUNT_SCALE(), SCALE);
  }

  /// @notice A zero discount returns the deployed CDO's virtualPrice unchanged.
  function testZeroDiscountReturnsVirtualPrice() external {
    uint256 virtualPrice = oracleCdo.virtualPrice(trancheToken);
    assertGt(virtualPrice, 0);
    assertEq(_price(0), virtualPrice);
  }

  /// @notice A 5% discount prices the real USDC tranche at 95% of its virtualPrice, rounded down.
  function testFivePercentDiscount() external {
    uint256 virtualPrice = oracleCdo.virtualPrice(trancheToken);
    assertGt(virtualPrice, 0);
    assertEq(_price(5e16), virtualPrice * 95 / 100);
  }

  /// @notice The exact 1.0 to 0.95 example uses the deployed token's 6 decimals.
  function testFivePercentDiscountAtUnitPrice() external {
    _mockVirtualPrice(ONE);
    assertEq(_price(5e16), 950_000);
  }

  /// @notice An existing oracle reads the new virtualPrice when the CDO's price changes.
  function testDiscountTracksVirtualPrice() external {
    _mockVirtualPrice(ONE);
    TranchesChainlinkOracle oracle = new TranchesChainlinkOracle(trancheToken, 5e16);
    (, int256 beforeAnswer,,,) = oracle.latestRoundData();
    assertEq(beforeAnswer, 950_000);
    _mockVirtualPrice(1_100_000);
    (, int256 afterAnswer,,,) = oracle.latestRoundData();
    assertEq(afterAnswer, 1_045_000);
  }

  /// @notice Zero and 5% discounts preserve the FalconX WETH Credit Vault's 18-decimal scaling.
  function testDiscountWith18DecimalsLoanToken() external {
    IIdleCDO wethVault = IIdleCDO(0x804eDB2e28338425c3e8f8CD60672237E286a5b2);
    address wethTranche = wethVault.AATranche();
    uint256 virtualPrice = wethVault.virtualPrice(wethTranche);
    assertGt(virtualPrice, 0);

    TranchesChainlinkOracle oracle = new TranchesChainlinkOracle(wethTranche, 5e16);
    (, int256 answer,,,) = oracle.latestRoundData();
    assertEq(oracle.loanToken(), wethVault.token());
    assertEq(oracle.decimals(), 18);
    assertEq(uint256(answer), virtualPrice * 95 / 100);

    TranchesChainlinkOracle undiscounted = new TranchesChainlinkOracle(wethTranche, 0);
    (, int256 undiscountedAnswer,,,) = undiscounted.latestRoundData();
    assertEq(uint256(undiscountedAnswer), virtualPrice);
  }

  /// @notice A 100% discount is accepted and prices the real collateral at zero.
  function testFullDiscountIsAccepted() external {
    assertEq(_price(SCALE), 0);
  }

  /// @notice The smallest discount rounds the real USDC tranche's positive price down by one unit.
  function testSmallestDiscountRoundsDown() external {
    uint256 virtualPrice = oracleCdo.virtualPrice(trancheToken);
    assertGt(virtualPrice, 0);
    assertLt(virtualPrice, SCALE);
    assertEq(_price(1), virtualPrice - 1);
  }

  /// @notice The largest discount below 100% rounds the real USDC tranche's price down to zero.
  function testLargestDiscountBelowFull() external {
    assertLt(oracleCdo.virtualPrice(trancheToken), SCALE);
    assertEq(_price(SCALE - 1), 0);
  }

  /// @notice Discounts above 100% are rejected.
  function testDiscountAboveFullReverts() external {
    vm.expectRevert(TranchesChainlinkOracle.DiscountTooHigh.selector);
    new TranchesChainlinkOracle(trancheToken, SCALE + 1);
  }

  /// @notice The maximum uint256 discount is rejected.
  function testMaxUintDiscountReverts() external {
    vm.expectRevert(TranchesChainlinkOracle.DiscountTooHigh.selector);
    new TranchesChainlinkOracle(trancheToken, type(uint256).max);
  }

  /// @notice Exact fractional prices round down, and exact integer results remain unchanged.
  function testRoundingDown() external {
    _mockVirtualPrice(1); // 1 * 0.95 = 0.95 -> 0
    assertEq(_price(5e16), 0);
    _mockVirtualPrice(3); // 3 * 0.9 = 2.7 -> 2
    assertEq(_price(1e17), 2);
    _mockVirtualPrice(19); // 19 * 0.95 = 18.05 -> 18
    assertEq(_price(5e16), 18);
    _mockVirtualPrice(20); // 20 * 0.95 = 19 exactly
    assertEq(_price(5e16), 19);
  }

  /// @notice The freshly compiled oracle runtime fits within the EIP-170 contract size limit.
  function testRuntimeSizeBelowEip170() external {
    TranchesChainlinkOracle oracle = new TranchesChainlinkOracle(trancheToken, 5e16);
    assertGt(address(oracle).code.length, 0);
    assertLe(address(oracle).code.length, EIP170_LIMIT);
  }

  /// @notice The script forwards the discount into a working Morpho oracle deployed through the real factory.
  function testDeployOracleScriptForwardsDiscount() external {
    DeployMetamorphoVault deployer = new DeployMetamorphoVault();
    assertGt(address(deployer.ORACLE_FACTORY()).code.length, 0);
    IMorphoChainlinkOracleV2 marketOracle = deployer.deployOracle(trancheToken, deployer.ORACLE_FACTORY(), 5e16);
    assertGt(address(marketOracle).code.length, 0);

    TranchesChainlinkOracle adapter = TranchesChainlinkOracle(address(marketOracle.BASE_FEED_1()));
    assertEq(adapter.discount(), 5e16);
    assertEq(adapter.collateralToken(), trancheToken);
    assertEq(adapter.loanTokenDecimals(), 6);
    assertEq(IERC20Detailed(trancheToken).decimals(), 18);
    // Morpho scales the 6-decimal feed for an 18-decimal collateral and a 6-decimal loan token.
    assertEq(marketOracle.SCALE_FACTOR(), 1e18);
    uint256 expectedPrice = oracleCdo.virtualPrice(trancheToken) * 95 / 100;
    (, int256 answer,,,) = adapter.latestRoundData();
    assertEq(uint256(answer), expectedPrice);
    assertEq(marketOracle.price(), expectedPrice * 1e18);
  }

  /// @notice The Morpho wrapper propagates a pending default and resumes discounted pricing at finalization.
  function testMorphoPriceDuringDefaultRecovery() external {
    DeployMetamorphoVault deployer = new DeployMetamorphoVault();
    IMorphoChainlinkOracleV2 marketOracle = deployer.deployOracle(trancheToken, deployer.ORACLE_FACTORY(), 5e16);
    address strategy = oracleCdo.strategy();
    bytes memory finalized = abi.encodeWithSignature("defaultRecoveryFinalized()");
    vm.mockCall(address(oracleCdo), abi.encodeWithSelector(IIdleCDOEpochVariant.defaulted.selector), abi.encode(true));
    vm.mockCall(strategy, finalized, abi.encode(false));
    vm.expectRevert(TranchesChainlinkOracle.DefaultRecoveryPending.selector);
    marketOracle.price();

    vm.mockCall(strategy, finalized, abi.encode(true));
    _mockVirtualPrice(400_000);
    assertEq(marketOracle.price(), 380_000 * marketOracle.SCALE_FACTOR());
    _mockVirtualPrice(0);
    assertEq(marketOracle.price(), 0);
  }

  /// @notice An unavailable Credit Vault status getter cannot silently re-enable quotes.
  function testCreditVaultStatusReadFailureReverts() external {
    bytes memory status = abi.encodeWithSelector(IIdleCDOEpochVariant.defaulted.selector);
    vm.mockCallRevert(address(oracleCdo), status, "");
    TranchesChainlinkOracle oracle = new TranchesChainlinkOracle(trancheToken, 0);
    vm.expectRevert();
    oracle.latestRoundData();

    vm.mockCall(address(oracleCdo), status, abi.encode(true));
    vm.mockCallRevert(oracleCdo.strategy(), abi.encodeWithSignature("defaultRecoveryFinalized()"), "");
    vm.expectRevert();
    oracle.latestRoundData();
  }

  /// @notice Any valid discount on the deployed tranche agrees with subtracting the rounded-up discount.
  function testFuzzDiscountedPrice(uint256 discount) external {
    discount = bound(discount, 0, SCALE);
    uint256 virtualPrice = oracleCdo.virtualPrice(trancheToken);
    uint256 reduction = virtualPrice * discount;
    uint256 expectedPrice = virtualPrice - reduction / SCALE - (reduction % SCALE == 0 ? 0 : 1);
    assertEq(_price(discount), expectedPrice);
  }

  /// @notice Any discount above 100% is rejected.
  function testFuzzDiscountAboveFullReverts(uint256 discount) external {
    discount = bound(discount, SCALE + 1, type(uint256).max);
    vm.expectRevert(TranchesChainlinkOracle.DiscountTooHigh.selector);
    new TranchesChainlinkOracle(trancheToken, discount);
  }
}
