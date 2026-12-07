// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.10;

import "forge-std/Test.sol";

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {IdleCDO} from "../../contracts/IdleCDO.sol";
import {IdleCDOTranche} from "../../contracts/IdleCDOTranche.sol";
import {IdleCDOEpochVariant} from "../../contracts/IdleCDOEpochVariant.sol";
import {IdleCreditVaultImpliedPrice} from "../../contracts/IdleCreditVaultImpliedPrice.sol";
import {IERC20Detailed} from "../../contracts/interfaces/IERC20Detailed.sol";
import {IERC4626} from "../../contracts/interfaces/IERC4626.sol";
import {IdleCreditVault} from "../../contracts/strategies/idle/IdleCreditVault.sol";
import {ProgrammableBorrower, StopEpochVaultLiquidityUnavailable} from "../../contracts/strategies/idle/ProgrammableBorrower.sol";
import {IMMVault} from "../../contracts/interfaces/morpho/IMMVault.sol";
import {IMorpho} from "../../contracts/interfaces/morpho/IMorpho.sol";
import {MockEpochInvariantERC20, MockEpochInvariantVault} from "./ProgrammableBorrowerEpochInvariant.t.sol";

error NotAllowed();
error InvalidAmount();
error InvalidAddress();
error InsufficientBorrowable();

contract MockStopEpochLiquidityVault is ERC20 {
  IERC20Detailed public immutable assetToken;
  uint256 public withdrawLimit = type(uint256).max;

  constructor(address _asset) ERC20("Stop Epoch Liquidity Vault", "SELV") {
    assetToken = IERC20Detailed(_asset);
  }

  function asset() external view returns (address) {
    return address(assetToken);
  }

  function convertToAssets(uint256 shares) public view returns (uint256) {
    uint256 supply = totalSupply();
    if (supply == 0) return shares;
    return shares * assetToken.balanceOf(address(this)) / supply;
  }

  function maxWithdraw(address owner) external view returns (uint256) {
    uint256 assets = convertToAssets(balanceOf(owner));
    return assets < withdrawLimit ? assets : withdrawLimit;
  }

  function setWithdrawLimit(uint256 assets) external {
    withdrawLimit = assets;
  }

  function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
    uint256 assetsBefore = assetToken.balanceOf(address(this));
    uint256 supply = totalSupply();
    shares = supply == 0 || assetsBefore == 0 ? assets : assets * supply / assetsBefore;
    assetToken.transferFrom(msg.sender, address(this), assets);
    _mint(receiver, shares);
  }

  function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
    require(assets <= withdrawLimit, "insufficient-liquidity");
    shares = _toSharesRoundUp(assets);
    if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
    _burn(owner, shares);
    assetToken.transfer(receiver, assets);
  }

  function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
    assets = convertToAssets(shares);
    require(assets <= withdrawLimit, "insufficient-liquidity");
    if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
    _burn(owner, shares);
    assetToken.transfer(receiver, assets);
  }

  function _toSharesRoundUp(uint256 assets) internal view returns (uint256 shares) {
    uint256 supply = totalSupply();
    uint256 managedAssets = assetToken.balanceOf(address(this));
    if (supply == 0 || managedAssets == 0) return assets;
    shares = assets * supply / managedAssets;
    if (shares * managedAssets < assets * supply) shares += 1;
  }
}

contract TestProgrammableBorrowerCreditVault is Test {
  using stdStorage for StdStorage;

  event BorrowerDefault(uint256 funds);

  address internal constant TL_MULTISIG = address(0xFb3bD022D5DAcF95eE28a6B07825D4Ff9C5b3814);
  address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
  address internal constant MORPHO_BLUE = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
  address internal constant STEAKHOUSE_USDC = 0xBEEF01735c132Ada46AA9aA4c54623cAA92A64CB;
  address internal constant GAUNTLET_USDC_PRIME = 0x8c106EEDAd96553e64287A5A6839c3Cc78afA3D0;
  address internal constant MORPHO_AAVE_USDC = 0xA5269A8e31B93Ff27B887B56720A25F844db0529;
  uint256 internal constant FORK_BLOCK = 19225935;
  uint256 internal constant GAUNTLET_FORK_BLOCK = 24850150;
  string internal constant BORROWER_NAME = "testBorrower";
  uint256 internal constant ONE_TRANCHE_TOKEN = 1e18;

  address internal owner = address(0xdeadbad);
  address internal rebalancer = address(0xbaddead);
  address internal manager = makeAddr("manager");
  address internal borrowerManager = makeAddr("borrowerManager");
  address internal placeholderBorrower = makeAddr("placeholderBorrower");
  address internal revolvingBorrower = makeAddr("revolvingBorrower");
  address internal authorizedExecutor = makeAddr("authorizedExecutor");

  uint256 internal initialProvidedApr = 10e18;
  uint256 internal oneScale;

  IdleCDO internal idleCDO;
  IdleCDOEpochVariant internal cdoEpoch;
  IdleCDOTranche internal aaTranche;
  IdleCDOTranche internal bbTranche;
  IERC20Detailed internal underlying;
  IdleCreditVault internal strategy;
  ProgrammableBorrower internal programmableBorrower;
  IMMVault internal morphoVault;

  function setUp() public {
    _setUpProgrammableBorrowerCreditVault(FORK_BLOCK, STEAKHOUSE_USDC);
  }

  function _setUpProgrammableBorrowerCreditVault(uint256 forkBlock, address vaultAddress) internal {
    vm.createSelectFork("mainnet", forkBlock);

    strategy = new IdleCreditVault();
    stdstore.target(address(strategy)).sig(strategy.token.selector).checked_write(address(0));
    strategy.initialize(USDC, owner, manager, placeholderBorrower, BORROWER_NAME, initialProvidedApr);

    cdoEpoch = new IdleCDOEpochVariant();
    stdstore.target(address(cdoEpoch)).sig(cdoEpoch.token.selector).checked_write(address(0));
    cdoEpoch.initialize(0, USDC, address(this), owner, rebalancer, address(strategy), 100000);
    idleCDO = IdleCDO(address(cdoEpoch));

    underlying = IERC20Detailed(USDC);
    aaTranche = IdleCDOTranche(idleCDO.AATranche());
    bbTranche = IdleCDOTranche(idleCDO.BBTranche());
    oneScale = 10 ** underlying.decimals();

    vm.prank(owner);
    strategy.setWhitelistedCDO(address(cdoEpoch));
    vm.prank(owner);
    strategy.setMaxApr(0);

    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, 100000, 0);
    cdoEpoch.setInstantWithdrawParams(3 days, 1.5e18, false);
    cdoEpoch.setEpochParams(36.5 days, 5 days);
    cdoEpoch.setKeyringParams(address(0), 0);
    vm.stopPrank();

    deal(USDC, address(this), 1_000_000 * oneScale, true);
    underlying.approve(address(cdoEpoch), type(uint256).max);

    ProgrammableBorrower programmableBorrowerImplementation = new ProgrammableBorrower();
    programmableBorrower = ProgrammableBorrower(address(new TransparentUpgradeableProxy(
      address(programmableBorrowerImplementation),
      makeAddr("programmableBorrowerProxyAdmin"),
      abi.encodeWithSelector(
        ProgrammableBorrower.initialize.selector,
        vaultAddress,
        address(cdoEpoch),
        address(this),
        manager,
        revolvingBorrower,
        365e18
      )
    )));
    morphoVault = IMMVault(vaultAddress);

    vm.prank(owner);
    strategy.setBorrower(address(programmableBorrower));

    vm.prank(owner);
    cdoEpoch.setIsProgrammableBorrower(true);

    vm.prank(manager);
    strategy.setAprs(0, 0);

    vm.prank(revolvingBorrower);
    underlying.approve(address(programmableBorrower), type(uint256).max);
  }

  function testProgrammableBorrowerStopEpochAutoRealizesInterestWithRealVault() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 5_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    assertApproxEqAbs(_programmableVaultAssets(), amount, 2, "epoch funds not parked in vault");

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(block.timestamp + 30 days);
    _accrueMorphoVaultInterest();

    uint256 expectedBorrowerInterest = programmableBorrower.borrowerInterestAccruedNow();
    uint256 expectedVaultInterest = programmableBorrower.vaultInterestAccrued();
    uint256 expectedTotalInterest = programmableBorrower.totalInterestDueNow();
    uint256 pricePre = cdoEpoch.virtualPrice(address(aaTranche));

    assertGt(expectedBorrowerInterest, 0, "borrower interest should accrue");
    assertGt(expectedVaultInterest, 0, "vault interest should accrue");

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();
    expectedBorrowerInterest = programmableBorrower.borrowerInterestAccruedNow();
    expectedVaultInterest = programmableBorrower.vaultInterestAccrued();
    expectedTotalInterest = programmableBorrower.totalInterestDueNow();

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    assertGt(cdoEpoch.virtualPrice(address(aaTranche)), pricePre, "AA price did not increase");
    assertApproxEqAbs(cdoEpoch.lastEpochInterest(), expectedTotalInterest, 10, "epoch interest mismatch");
    assertApproxEqAbs(
      programmableBorrower.borrowerInterestDebt(),
      expectedBorrowerInterest,
      5,
      "fronted borrower interest debt mismatch"
    );
    assertApproxEqAbs(programmableBorrower.borrowerInterestAccruedNow(), 0, 2, "current borrower interest not cleared");
    assertEq(strategy.unscaledApr(), 0, "strategy apr should stay zero");
  }

  function testImpliedVirtualPriceUsesProgrammableBorrowerInterestDuringEpoch() external {
    IdleCreditVaultImpliedPrice impliedPrice = new IdleCreditVaultImpliedPrice();
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 5_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(block.timestamp + 30 days);
    _accrueMorphoVaultInterest();

    uint256 totalInterest = programmableBorrower.totalInterestDueNow();
    uint256 basePrice = cdoEpoch.virtualPrice(address(aaTranche));
    uint256 trancheSupply = aaTranche.totalSupply();
    uint256 expectedPrice = ((trancheSupply * basePrice / ONE_TRANCHE_TOKEN) + totalInterest) *
      ONE_TRANCHE_TOKEN /
      trancheSupply;

    assertEq(cdoEpoch.expectedEpochInterest(), 0, "test setup should use APR0 expected interest");
    assertGt(totalInterest, 0, "programmable borrower interest should accrue");
    assertEq(
      impliedPrice.impliedVirtualPrice(address(aaTranche)),
      expectedPrice,
      "AA implied price should use programmable borrower interest"
    );
  }

  function testProgrammableBorrowerVaultLossDoesNotReduceSettledBorrowerDebt() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 5_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    // Simulate a real loss on the MetaMorpho position by moving actual vault shares away from the
    // programmable borrower. This keeps the test on a real fork with the live deployed vault while
    // exercising the accounting branch where the vault sleeve is down.
    uint256 sharesToRescue = morphoVault.balanceOf(address(programmableBorrower)) / 5;
    assertGt(sharesToRescue, 0, "expected programmable borrower shares");
    programmableBorrower.rescueTokens(address(morphoVault), makeAddr("shareSink"), sharesToRescue);

    uint256 expectedBorrowerInterest = programmableBorrower.borrowerInterestAccruedNow();
    uint256 expectedVaultLoss = programmableBorrower.vaultLoss();
    uint256 expectedTotalInterest = programmableBorrower.totalInterestDueNow();

    assertGt(expectedBorrowerInterest, 0, "borrower interest should accrue");
    assertGt(expectedVaultLoss, 0, "vault loss should be recognized");
    assertLt(expectedTotalInterest, expectedBorrowerInterest, "pool interest should be net of vault loss");

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    assertApproxEqAbs(cdoEpoch.lastEpochInterest(), expectedTotalInterest, 10, "epoch interest mismatch");
    assertApproxEqAbs(
      programmableBorrower.borrowerInterestDebt(),
      expectedBorrowerInterest,
      5,
      "contractual borrower debt should not be reduced by vault loss"
    );
  }

  function testProgrammableBorrowerRequestWithdrawNeverCreatesInstantWithdraws() external {
    uint256 amount = 10_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);

    // Force the generic APR-drop predicate so this test proves programmable mode bypasses the
    // instant-withdraw path explicitly, rather than relying only on the current APR=0 operating mode.
    stdstore.target(address(cdoEpoch)).sig(cdoEpoch.lastEpochApr.selector).checked_write(5e18);

    uint256 requested = cdoEpoch.requestWithdraw(0, address(aaTranche));

    assertEq(strategy.pendingInstantWithdraws(), 0, "programmable mode should not create instant withdraws");
    assertEq(strategy.instantWithdrawsRequests(address(this)), 0, "instant withdraw receipt should stay empty");
    assertEq(strategy.pendingWithdraws(), requested, "request should use the normal withdraw path");
  }

  function testProgrammableBorrowerGetInstantWithdrawFundsIsUnsupported() external {
    uint256 amount = 10_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.warp(block.timestamp + cdoEpoch.instantWithdrawDelay() + 1);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.getInstantWithdrawFunds();
  }

  function testProgrammableBorrowerStopEpochDoesNotTrustBrokenMaxWithdraw() external {
    _setUpProgrammableBorrowerCreditVault(GAUNTLET_FORK_BLOCK, GAUNTLET_USDC_PRIME);

    IERC4626 gauntletVault = IERC4626(GAUNTLET_USDC_PRIME);
    uint256 amount = 10_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);

    uint256 withdrawReceipt = cdoEpoch.requestWithdraw(aaTranche.balanceOf(address(this)) / 2, address(aaTranche));
    assertGt(withdrawReceipt, 0, "expected a pending withdraw receipt");

    _startEpochAndCheckPrices(0);

    assertGt(gauntletVault.balanceOf(address(programmableBorrower)), 0, "idle funds not parked in gauntlet vault");
    assertEq(gauntletVault.maxWithdraw(address(programmableBorrower)), 0, "regression prerequisite changed");
    assertGt(strategy.pendingWithdraws(), 0, "stop epoch should need liquidity recall");

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    assertFalse(cdoEpoch.defaulted(), "stop epoch should not default just because maxWithdraw is zero");
    assertEq(strategy.pendingWithdraws(), 0, "pending withdraws should be funded");
  }

  function testProgrammableBorrowerStopEpochRevertsWhenVaultLiquidityUnavailable() external {
    MockStopEpochLiquidityVault limitedVault = new MockStopEpochLiquidityVault(USDC);
    uint256 amount = 10_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);
    vm.prank(manager);
    programmableBorrower.setVault(address(limitedVault));

    idleCDO.depositAA(amount);
    cdoEpoch.requestWithdraw(aaTranche.balanceOf(address(this)) / 2, address(aaTranche));
    _startEpochAndCheckPrices(0);

    uint256 pendingWithdraws = strategy.pendingWithdraws();
    assertGt(pendingWithdraws, 1, "stop epoch should need liquidity recall");
    assertGe(limitedVault.convertToAssets(limitedVault.balanceOf(address(programmableBorrower))), pendingWithdraws);
    limitedVault.setWithdrawLimit(pendingWithdraws - 1);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.expectRevert(abi.encodeWithSelector(StopEpochVaultLiquidityUnavailable.selector));
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    assertFalse(cdoEpoch.defaulted(), "vault liquidity failure should not default");
    assertTrue(cdoEpoch.isEpochRunning(), "epoch should remain running after retryable failure");
    assertTrue(programmableBorrower.epochAccountingActive(), "borrower accounting should remain active");
    assertEq(strategy.pendingWithdraws(), pendingWithdraws, "withdraw requests should remain pending");
  }

  function testProgrammableBorrowerClosePoolRealizesInterestWithRealVault() external {
    uint256 amount = 10_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    uint256 expectedInterest = programmableBorrower.totalInterestDueNow();
    assertGt(expectedInterest, 0, "expected morpho interest before close");

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 1);

    assertApproxEqAbs(cdoEpoch.lastEpochInterest(), expectedInterest, 10, "close pool interest mismatch");
    assertEq(cdoEpoch.defaulted(), false, "pool should not default");
    assertEq(cdoEpoch.epochEndDate(), 0, "epoch should be closed");
    assertEq(cdoEpoch.disableInstantWithdraw(), true, "instant withdraw should be disabled after close");
    assertEq(cdoEpoch.allowInstantWithdraw(), true, "withdraw claims should be allowed after close");
  }

  function testProgrammableBorrowerClosePoolDefaultsWhenPrincipalStillOutstanding() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 4_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 expectedLiability =
      strategy.balanceOf(address(cdoEpoch)) + programmableBorrower.totalInterestDueNow() + strategy.pendingWithdraws();

    vm.expectEmit(address(cdoEpoch));
    emit BorrowerDefault(expectedLiability);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 1);

    assertEq(cdoEpoch.defaulted(), true, "close pool should default with outstanding principal");
    assertEq(cdoEpoch.isEpochRunning(), false, "epoch should stop on default");
    assertFalse(programmableBorrower.epochAccountingActive(), "borrower accounting should stop on default");
    assertEq(programmableBorrower.borrowerInterestDebt(), 0, "default path should not settle borrower debt");
  }

  function testProgrammableBorrowerClosePoolAfterFullRepayRecognizesBorrowerInterest() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 4_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(block.timestamp + 15 days);

    uint256 expectedBorrowerInterest = programmableBorrower.borrowerInterestAccruedNow();
    assertGt(expectedBorrowerInterest, 0, "borrower interest should accrue before repay");

    deal(USDC, revolvingBorrower, underlying.balanceOf(revolvingBorrower) + expectedBorrowerInterest, true);
    vm.prank(revolvingBorrower);
    programmableBorrower.repay(drawAmount + expectedBorrowerInterest);

    assertEq(programmableBorrower.borrowerPrincipal(), 0, "principal should be cleared before close");
    assertApproxEqAbs(programmableBorrower.borrowerInterestAccruedNow(), 0, 2, "accrued interest should be cleared before close");

    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 expectedTotalInterest = programmableBorrower.totalInterestDueNow();
    assertGe(expectedTotalInterest, expectedBorrowerInterest, "repaid borrower interest should still contribute to close interest");

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 1);

    assertEq(cdoEpoch.defaulted(), false, "close pool should succeed after full repay");
    assertEq(cdoEpoch.epochEndDate(), 0, "pool should be closed");
    assertApproxEqAbs(
      cdoEpoch.lastEpochInterest(),
      expectedTotalInterest,
      10,
      "close-pool interest should match programmable borrower accounting after full repay"
    );
  }

  function testProgrammableBorrowerMultipleBorrowRepayCyclesWithinSingleEpoch() external {
    uint256 amount = 10_000 * oneScale;
    uint256 firstDraw = 4_000 * oneScale;
    uint256 secondDraw = 1_000 * oneScale;
    uint256 principalRepaidInEpoch = 1_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(firstDraw);

    vm.warp(block.timestamp + 10 days);
    uint256 firstPeriodInterest = _onePercentPerDayInterest(firstDraw, 10);
    assertApproxEqAbs(
      programmableBorrower.borrowerInterestAccruedNow(),
      firstPeriodInterest,
      2,
      "first borrow leg should accrue 1% per day"
    );

    deal(USDC, revolvingBorrower, firstPeriodInterest + principalRepaidInEpoch, true);
    vm.prank(revolvingBorrower);
    programmableBorrower.repay(firstPeriodInterest + principalRepaidInEpoch);

    assertEq(
      programmableBorrower.borrowerPrincipal(),
      firstDraw - principalRepaidInEpoch,
      "principal should be reduced by the same-epoch repayment"
    );
    assertApproxEqAbs(programmableBorrower.borrowerInterestAccruedNow(), 0, 2, "first interest leg should be fully repaid");

    vm.warp(block.timestamp + 5 days);
    uint256 secondPeriodInterest = _onePercentPerDayInterest(firstDraw - principalRepaidInEpoch, 5);
    assertApproxEqAbs(
      programmableBorrower.borrowerInterestAccruedNow(),
      secondPeriodInterest,
      2,
      "interest should continue on the reduced principal"
    );

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(secondDraw);

    vm.warp(block.timestamp + 22 days);
    _accrueMorphoVaultInterest();

    uint256 thirdPeriodInterest = _onePercentPerDayInterest(firstDraw, 22);
    uint256 outstandingBorrowerInterest = secondPeriodInterest + thirdPeriodInterest;
    uint256 totalBorrowerInterestForEpoch = firstPeriodInterest + outstandingBorrowerInterest;
    uint256 manualMorphoGain =
      _programmableVaultAssets() +
      firstDraw +
      secondDraw -
      (amount + principalRepaidInEpoch);
    uint256 expectedTotalInterest = manualMorphoGain + outstandingBorrowerInterest;

    assertApproxEqAbs(
      programmableBorrower.borrowerInterestAccruedNow(),
      outstandingBorrowerInterest,
      2,
      "outstanding borrower interest should match the unrepaid legs"
    );
    assertGe(expectedTotalInterest, totalBorrowerInterestForEpoch, "repaid same-epoch interest should remain visible as epoch profit");
    assertApproxEqAbs(
      programmableBorrower.totalInterestDueNow(),
      expectedTotalInterest,
      20,
      "manual epoch interest should match borrower accounting across same-epoch cycles"
    );

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    assertApproxEqAbs(cdoEpoch.lastEpochInterest(), expectedTotalInterest, 20, "epoch interest mismatch after same-epoch cycles");
    assertApproxEqAbs(
      programmableBorrower.borrowerInterestDebt(),
      outstandingBorrowerInterest,
      5,
      "only the unpaid borrower interest should be settled into debt"
    );
  }

  function testProgrammableBorrowerBorrowInOneEpochAndRepayInNextEpoch() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 4_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    uint256 debtFromEpoch0 = programmableBorrower.borrowerInterestDebt();
    assertGt(debtFromEpoch0, 0, "first epoch should front borrower interest");
    assertEq(programmableBorrower.borrowerPrincipal(), drawAmount, "principal should carry into the next epoch");

    _startEpochAndCheckPrices(1);
    uint256 bufferedVaultInterestAtStart = programmableBorrower.vaultInterestAccrued();
    uint256 epoch1StartAssets = programmableBorrower.epochStartVaultAssets();

    vm.warp(block.timestamp + 5 days);
    uint256 unfrontedInterestAtRepay = programmableBorrower.borrowerInterestAccruedNow();
    assertGt(unfrontedInterestAtRepay, 0, "carried principal should accrue fresh interest before next-epoch repay");
    uint256 repayAmount = debtFromEpoch0 + unfrontedInterestAtRepay + drawAmount;

    deal(USDC, revolvingBorrower, repayAmount, true);
    vm.prank(revolvingBorrower);
    programmableBorrower.repay(repayAmount);

    assertEq(programmableBorrower.borrowerInterestDebt(), 0, "previous epoch debt should be cleared");
    assertEq(programmableBorrower.borrowerPrincipal(), 0, "principal should be fully repaid");
    assertApproxEqAbs(programmableBorrower.borrowerInterestAccruedNow(), 0, 2, "current epoch accrued interest should be cleared");

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    uint256 expectedEpoch1Interest =
      bufferedVaultInterestAtStart +
      _programmableVaultAssets() -
      (epoch1StartAssets + debtFromEpoch0 + drawAmount);
    assertGe(expectedEpoch1Interest, unfrontedInterestAtRepay, "only the newly accrued unfronted interest should remain as new epoch profit");
    assertApproxEqAbs(
      programmableBorrower.totalInterestDueNow(),
      expectedEpoch1Interest,
      20,
      "manual epoch-1 interest should exclude repaid prior-epoch debt"
    );

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    assertApproxEqAbs(cdoEpoch.lastEpochInterest(), expectedEpoch1Interest, 20, "epoch-1 interest mismatch");
    assertEq(programmableBorrower.borrowerInterestDebt(), 0, "no new borrower debt should be fronted after a full next-epoch repay");
  }

  function testProgrammableBorrowerBufferVaultYieldIsRealizedAtNextStop() external {
    uint256 amount = 10_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    uint256 priceAfterEpoch0Stop = cdoEpoch.virtualPrice(address(aaTranche));
    uint256 vaultAssetsAfterEpoch0Stop = _programmableVaultAssets();

    vm.warp(cdoEpoch.epochEndDate() + cdoEpoch.bufferPeriod() + 1);
    _accrueMorphoVaultInterest();

    uint256 bufferVaultYield = _programmableVaultAssets() - vaultAssetsAfterEpoch0Stop;
    assertGt(bufferVaultYield, 0, "expected vault yield during the buffer");

    uint256 aaPricePre = cdoEpoch.virtualPrice(address(aaTranche));
    uint256 bbPricePre = cdoEpoch.virtualPrice(address(bbTranche));

    vm.prank(manager);
    cdoEpoch.startEpoch();

    assertApproxEqAbs(cdoEpoch.virtualPrice(address(aaTranche)), aaPricePre, 1, "AA price changed on start: 1");
    assertApproxEqAbs(cdoEpoch.virtualPrice(address(bbTranche)), bbPricePre, 1, "BB price changed on start: 1");

    assertApproxEqAbs(
      programmableBorrower.vaultInterestAccrued(),
      bufferVaultYield,
      20,
      "buffer vault yield should remain pending after the next epoch starts"
    );

    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 expectedEpoch1Interest = programmableBorrower.totalInterestDueNow();
    assertGe(expectedEpoch1Interest, bufferVaultYield, "buffer vault yield should still contribute before the next stop");

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    assertGe(cdoEpoch.lastEpochInterest(), bufferVaultYield, "buffer vault yield should be realized at next stop");
    assertGt(
      cdoEpoch.virtualPrice(address(aaTranche)),
      priceAfterEpoch0Stop,
      "AA tranche price should increase once the buffered vault yield is realized"
    );
  }

  function testProgrammableBorrowerRepayClearsFrontedDebtAndRedeploysCashWithRealVault() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 4_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    uint256 frontedDebt = programmableBorrower.borrowerInterestDebt();
    assertGt(frontedDebt, 0, "expected fronted interest debt");

    _startEpochAndCheckPrices(1);

    uint256 vaultAssetsPre = _programmableVaultAssets();
    uint256 principalPre = programmableBorrower.borrowerPrincipal();

    deal(USDC, revolvingBorrower, frontedDebt, true);
    vm.prank(revolvingBorrower);
    programmableBorrower.repay(frontedDebt);

    assertEq(programmableBorrower.borrowerInterestDebt(), 0, "fronted debt not cleared");
    assertEq(programmableBorrower.borrowerPrincipal(), principalPre, "principal should not change");
    assertApproxEqAbs(_programmableVaultAssets() - vaultAssetsPre, frontedDebt, 5, "repayment not redeployed");
  }

  function testProgrammableBorrowerRepayWhenEpochInactiveKeepsCashOnHand() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 4_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    uint256 frontedDebt = programmableBorrower.borrowerInterestDebt();
    uint256 vaultAssetsPre = _programmableVaultAssets();
    uint256 onHandPre = underlying.balanceOf(address(programmableBorrower));

    deal(USDC, revolvingBorrower, frontedDebt, true);
    vm.prank(revolvingBorrower);
    programmableBorrower.repay(frontedDebt);

    assertEq(programmableBorrower.borrowerInterestDebt(), 0, "fronted debt not cleared");
    assertApproxEqAbs(
      underlying.balanceOf(address(programmableBorrower)) - onHandPre,
      frontedDebt,
      2,
      "repayment should stay on-hand while epoch is inactive"
    );
    assertApproxEqAbs(_programmableVaultAssets(), vaultAssetsPre, 2, "inactive repayment should not redeploy");
  }

  function testProgrammableBorrowerStopEpochSettlesFullBorrowerInterestWithApr0PendingWithdraws() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 2_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    cdoEpoch.requestWithdraw(aaTranche.balanceOf(address(this)) / 2, address(aaTranche));
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    uint256 expectedBorrowerInterest = programmableBorrower.borrowerInterestAccruedNow();
    assertGt(expectedBorrowerInterest, 0, "borrower interest should accrue");

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    assertApproxEqAbs(
      programmableBorrower.borrowerInterestDebt(),
      expectedBorrowerInterest,
      5,
      "apr0 pending withdraws should not reduce settled borrower debt"
    );
    assertApproxEqAbs(programmableBorrower.borrowerInterestAccruedNow(), 0, 2, "current borrower interest not cleared");
  }

  function testProgrammableBorrowerStopEpochDefaultsWhenVaultCannotReturnEnoughLiquidity() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 1_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    // Make the programmable borrower insolvent from IdleCDO's perspective by removing most of the
    // remaining MetaMorpho position before the close-pool recall.
    uint256 sharesToRescue = morphoVault.balanceOf(address(programmableBorrower)) * 9 / 10;
    programmableBorrower.rescueTokens(address(morphoVault), makeAddr("shareSinkDefault"), sharesToRescue);

    uint256 accruedBefore = programmableBorrower.borrowerInterestAccruedNow();
    assertGt(accruedBefore, 0, "expected accrued borrower interest before default");

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 1);

    assertEq(cdoEpoch.defaulted(), true, "pool should default");
    assertEq(cdoEpoch.allowInstantWithdraw(), true, "instant withdraw should be allowed after default");
    assertEq(cdoEpoch.isEpochRunning(), false, "epoch should stop on default");
    assertFalse(programmableBorrower.epochAccountingActive(), "borrower accounting should stop on default");
    assertEq(programmableBorrower.borrowerInterestDebt(), 0, "default path should not settle borrower debt");
    assertApproxEqAbs(
      programmableBorrower.borrowerInterestAccruedNow(),
      accruedBefore,
      5,
      "borrower accrued interest should remain un-settled on default"
    );
  }

  function testProgrammableBorrowerDefaultCheckpointsPositiveStopInterest() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 1_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    uint256 expectedInterest = programmableBorrower.totalInterestDueNow();
    assertGt(expectedInterest, 0, "expected positive pool-facing interest before default");

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 1);

    assertEq(cdoEpoch.defaulted(), true, "pool should default");
    assertApproxEqAbs(cdoEpoch.expectedEpochInterest(), expectedInterest, 5, "default interest basis not checkpointed");
  }

  function testProgrammableBorrowerRequiresMintedInterest() external {
    idleCDO.depositAA(10_000 * oneScale);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.startEpoch();
  }

  function testProgrammableBorrowerRejectsManualInterestOverride() external {
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(10_000 * oneScale);
    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 1_000 * oneScale);
  }

  function testSetBorrowerAprCheckpointsAccruedInterest() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 5_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    // Borrower draws funds (APR is 365e18 = ~1% per day)
    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    // Advance 15 days and let interest accrue at the initial APR
    vm.warp(block.timestamp + 15 days);

    uint256 interestBefore = programmableBorrower.borrowerInterestAccruedNow();
    assertGt(interestBefore, 0, "should have accrued interest at initial APR");

    // Change APR to double — this should checkpoint first at the old rate
    programmableBorrower.setBorrowerApr(730e18);

    // Verify the checkpoint stored interest at the old rate
    uint256 checkpointed = programmableBorrower.borrowerInterestAccrued();
    assertEq(checkpointed, interestBefore, "interest should be checkpointed at old rate");

    // Advance another 15 days
    vm.warp(block.timestamp + 15 days);

    // Interest for the second period should accrue at the new (doubled) rate
    uint256 interestFinal = programmableBorrower.borrowerInterestAccruedNow();
    uint256 newPeriodInterest = interestFinal - checkpointed;

    // Both periods are 15 days; new APR is 2x old, so new-period interest ≈ 2x first-period
    assertApproxEqRel(newPeriodInterest, interestBefore * 2, 0.01e18, "second period should accrue at double rate");
  }

  function testSetVaultRejectsWrongAssetVault() external {
    address wethVault = 0x38989BBA00BDF8181F4082995b3DEAe96163aC5D;

    vm.expectRevert(abi.encodeWithSelector(InvalidAddress.selector));
    programmableBorrower.setVault(wethVault);
  }

  function testSetBorrowerRevertsDuringActiveEpoch() external {
    uint256 amount = 10_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    programmableBorrower.setBorrower(makeAddr("borrowerWhileActive"));
  }

  function testSetBorrowerRevertsWithOutstandingExposureAfterStop() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 4_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    assertGt(programmableBorrower.borrowerPrincipal(), 0, "expected principal to remain outstanding");

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    programmableBorrower.setBorrower(makeAddr("borrowerWithExposure"));
  }

  function testSetVaultRevertsDuringActiveEpoch() external {
    uint256 amount = 10_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    programmableBorrower.setVault(MORPHO_AAVE_USDC);
  }

  function testSetVaultRevertsWhenCurrentVaultSharesStillExist() external {
    uint256 amount = 10_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    assertGt(morphoVault.balanceOf(address(programmableBorrower)), 0, "expected old vault shares to remain");

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    programmableBorrower.setVault(MORPHO_AAVE_USDC);
  }

  function testSetManagerOnlyOwner() external {
    assertEq(programmableBorrower.manager(), manager, "manager should be initialized");

    vm.expectRevert("Ownable: caller is not the owner");
    vm.prank(revolvingBorrower);
    programmableBorrower.setManager(borrowerManager);

    programmableBorrower.setManager(borrowerManager);
    assertEq(programmableBorrower.manager(), borrowerManager, "owner should update manager");

    programmableBorrower.setManager(address(0));
    assertEq(programmableBorrower.manager(), address(0), "owner should be able to clear manager");
  }

  function testSetAuthorizedExecutorOnlyOwner() external {
    assertFalse(programmableBorrower.authorizedExecutors(authorizedExecutor), "executor should start unauthorized");

    vm.expectRevert("Ownable: caller is not the owner");
    vm.prank(revolvingBorrower);
    programmableBorrower.setAuthorizedExecutor(authorizedExecutor, true);

    programmableBorrower.setAuthorizedExecutor(authorizedExecutor, true);
    assertTrue(programmableBorrower.authorizedExecutors(authorizedExecutor), "owner should authorize executor");

    programmableBorrower.setAuthorizedExecutor(authorizedExecutor, false);
    assertFalse(programmableBorrower.authorizedExecutors(authorizedExecutor), "owner should revoke executor");
  }

  function testManagerCanOperateRoutineAdminFunctions() external {
    uint256 amount = 10_000 * oneScale;
    address newBorrower = makeAddr("newBorrower");

    programmableBorrower.setManager(borrowerManager);

    vm.prank(borrowerManager);
    programmableBorrower.setBorrower(newBorrower);
    assertEq(programmableBorrower.borrower(), newBorrower, "manager should update borrower");

    vm.prank(borrowerManager);
    programmableBorrower.setBorrowerApr(730e18);
    assertEq(programmableBorrower.borrowerApr(), 730e18, "manager should update borrower apr");

    vm.prank(borrowerManager);
    programmableBorrower.setVault(STEAKHOUSE_USDC);
    assertEq(address(programmableBorrower.vault()), STEAKHOUSE_USDC, "manager should update vault");

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    uint256 sharesBefore = morphoVault.balanceOf(address(programmableBorrower));
    assertGt(sharesBefore, 0, "expected vault shares before emergency exit");

    vm.prank(borrowerManager);
    programmableBorrower.emergencyExitVault(0);

    assertEq(morphoVault.balanceOf(address(programmableBorrower)), 0, "manager should redeem all shares");
    assertApproxEqAbs(
      underlying.balanceOf(address(programmableBorrower)),
      amount,
      2,
      "redeemed underlying should return to programmable borrower"
    );
  }

  function testTotalInterestDueNowFloorsAtZeroWhenVaultLossExceedsGains() external {
    uint256 amount = 10_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    uint256 sharesToRescue = morphoVault.balanceOf(address(programmableBorrower)) * 9 / 10;
    programmableBorrower.rescueTokens(address(morphoVault), makeAddr("shareSinkZeroFloor"), sharesToRescue);

    assertGt(programmableBorrower.vaultLoss(), 0, "expected vault loss");
    assertEq(programmableBorrower.totalInterestDueNow(), 0, "net interest should floor at zero");
  }

  // ─── Access Control ────────────────────────────────────────────────────

  function testBorrowRevertsForNonBorrower() external {
    uint256 amount = 10_000 * oneScale;
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    // Non-borrower should revert
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    programmableBorrower.borrow(1_000 * oneScale);
  }

  function testExecuteBorrowByAuthorizedExecutorTransfersFundsToBorrower() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 1_500 * oneScale;

    programmableBorrower.setAuthorizedExecutor(authorizedExecutor, true);

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    uint256 borrowerBalPre = underlying.balanceOf(revolvingBorrower);

    vm.prank(authorizedExecutor);
    programmableBorrower.executeBorrow(drawAmount);

    assertEq(programmableBorrower.borrowerPrincipal(), drawAmount, "borrow should increase borrower principal");
    assertEq(
      underlying.balanceOf(revolvingBorrower), borrowerBalPre + drawAmount, "borrow should pay borrower wallet"
    );
    assertEq(underlying.balanceOf(authorizedExecutor), 0, "executor should not receive funds");
  }

  function testExecuteBorrowZeroUsesAllAvailable() external {
    uint256 amount = 10_000 * oneScale;

    programmableBorrower.setAuthorizedExecutor(authorizedExecutor, true);

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    cdoEpoch.requestWithdraw(aaTranche.balanceOf(address(this)) / 2, address(aaTranche));
    _startEpochAndCheckPrices(0);

    uint256 available = programmableBorrower.availableToBorrow();
    uint256 borrowerBalPre = underlying.balanceOf(revolvingBorrower);

    vm.prank(authorizedExecutor);
    programmableBorrower.executeBorrow(0);

    assertGt(available, 0, "expected available amount");
    assertEq(programmableBorrower.borrowerPrincipal(), available, "borrow(0) should draw all available funds");
    assertEq(
      underlying.balanceOf(revolvingBorrower), borrowerBalPre + available, "borrow(0) should pay the borrower wallet"
    );
  }

  function testBorrowRevertsWhenEpochInactive() external {
    // No epoch started — borrowing should revert
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(100 * oneScale);
  }

  function testBorrowZeroUsesAllAvailable() external {
    uint256 amount = 10_000 * oneScale;
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    cdoEpoch.requestWithdraw(aaTranche.balanceOf(address(this)) / 2, address(aaTranche));
    _startEpochAndCheckPrices(0);

    uint256 available = programmableBorrower.availableToBorrow();
    uint256 borrowerBalPre = underlying.balanceOf(revolvingBorrower);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(0);

    assertGt(available, 0, "expected available amount");
    assertEq(programmableBorrower.borrowerPrincipal(), available, "borrow(0) should draw all available funds");
    assertEq(
      underlying.balanceOf(revolvingBorrower), borrowerBalPre + available, "borrow(0) should pay the borrower wallet"
    );
  }

  function testBorrowZeroRevertsWhenNothingIsAvailable() external {
    uint256 amount = 10_000 * oneScale;
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    cdoEpoch.requestWithdraw(0, address(aaTranche));
    _startEpochAndCheckPrices(0);

    assertEq(programmableBorrower.availableToBorrow(), 0, "expected no available liquidity");

    vm.expectRevert(abi.encodeWithSelector(InvalidAmount.selector));
    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(0);
  }

  function testBorrowRevertsWhenExceedingAvailable() external {
    uint256 amount = 10_000 * oneScale;
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    // Request half the position before the facility sets aside its liquidity reserve.
    cdoEpoch.requestWithdraw(aaTranche.balanceOf(address(this)) / 2, address(aaTranche));
    _startEpochAndCheckPrices(0);

    uint256 available = programmableBorrower.availableToBorrow();
    // Try to borrow more than available
    vm.expectRevert(abi.encodeWithSelector(InsufficientBorrowable.selector));
    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(available + 1);
  }

  function testRepayRevertsForNonBorrower() external {
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    programmableBorrower.repay(100 * oneScale);
  }

  function testRepayZeroRevertsWhenNothingIsOwed() external {
    vm.expectRevert(abi.encodeWithSelector(InvalidAmount.selector));
    vm.prank(revolvingBorrower);
    programmableBorrower.repay(0);
  }

  function testExecuteRepayByAuthorizedExecutorPullsFromBorrowerAllowance() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 4_000 * oneScale;

    programmableBorrower.setAuthorizedExecutor(authorizedExecutor, true);

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(block.timestamp + 5 days);

    uint256 interestOwedNow = programmableBorrower.borrowerInterestOwedNow();
    uint256 totalOwed = drawAmount + interestOwedNow;
    deal(USDC, revolvingBorrower, totalOwed, true);

    vm.prank(authorizedExecutor);
    (uint256 interestPaid, uint256 principalPaid) = programmableBorrower.executeRepay(0);

    assertEq(interestPaid, interestOwedNow, "executor repay should clear live interest");
    assertEq(principalPaid, drawAmount, "executor repay should clear full principal");
    assertEq(programmableBorrower.borrowerInterestDebt(), 0, "fronted debt should remain cleared");
    assertEq(programmableBorrower.borrowerPrincipal(), 0, "principal should be fully cleared");
    assertApproxEqAbs(programmableBorrower.borrowerInterestAccruedNow(), 0, 2, "live accrued interest should be cleared");
    assertEq(underlying.balanceOf(revolvingBorrower), 0, "repayment should be pulled from borrower wallet");
  }

  function testRepayCapsRequestedAmountToTrackedDebt() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 4_000 * oneScale;
    uint256 extra = 1_000 * oneScale;

    programmableBorrower.setAuthorizedExecutor(authorizedExecutor, true);

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(block.timestamp + 5 days);

    uint256 totalOwed = programmableBorrower.borrowerPrincipal() + programmableBorrower.borrowerInterestOwedNow();
    deal(USDC, revolvingBorrower, totalOwed + extra, true);

    vm.prank(authorizedExecutor);
    (uint256 interestPaid, uint256 principalPaid) = programmableBorrower.executeRepay(totalOwed + extra);

    assertEq(interestPaid + principalPaid, totalOwed, "repay should be capped to tracked debt");
    assertEq(underlying.balanceOf(revolvingBorrower), extra, "repay should not pull excess borrower funds");
    assertEq(programmableBorrower.borrowerInterestDebt(), 0, "fronted debt should remain cleared");
    assertEq(programmableBorrower.borrowerPrincipal(), 0, "principal should be fully cleared");
    assertApproxEqAbs(programmableBorrower.borrowerInterestAccruedNow(), 0, 2, "live accrued interest should be cleared");
  }

  function testRepayZeroRepaysEverythingOwed() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 4_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    uint256 totalOwed = programmableBorrower.borrowerInterestDebt()
      + programmableBorrower.borrowerInterestAccruedNow()
      + programmableBorrower.borrowerPrincipal();
    assertGt(totalOwed, 0, "expected outstanding debt");

    deal(USDC, revolvingBorrower, totalOwed, true);
    vm.prank(revolvingBorrower);
    (uint256 interestPaid, uint256 principalPaid) = programmableBorrower.repay(0);

    assertEq(interestPaid + principalPaid, totalOwed, "repay(0) should clear the full tracked obligation");
    assertEq(programmableBorrower.borrowerInterestDebt(), 0, "fronted debt should be cleared");
    assertEq(programmableBorrower.borrowerPrincipal(), 0, "principal should be cleared");
    assertApproxEqAbs(programmableBorrower.borrowerInterestAccruedNow(), 0, 2, "accrued interest should be cleared");
  }

  function testRepayZeroUsesBorrowerInterestOwedNowIncludingUncheckpointedInterest() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 4_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(block.timestamp + 5 days);

    uint256 principalBefore = programmableBorrower.borrowerPrincipal();
    uint256 interestOwedNow = programmableBorrower.borrowerInterestOwedNow();
    uint256 totalOwed = principalBefore + interestOwedNow;
    assertEq(principalBefore, drawAmount, "unexpected outstanding principal");
    assertGt(interestOwedNow, 0, "expected live accrued interest before repay");

    deal(USDC, revolvingBorrower, totalOwed, true);
    vm.prank(revolvingBorrower);
    (uint256 interestPaid, uint256 principalPaid) = programmableBorrower.repay(0);

    assertEq(interestPaid, interestOwedNow, "repay(0) should clear the live borrowerInterestOwedNow amount");
    assertEq(principalPaid, principalBefore, "repay(0) should clear the full outstanding principal");
    assertEq(underlying.balanceOf(revolvingBorrower), 0, "repay(0) should transfer the full currently owed amount");
    assertEq(programmableBorrower.borrowerInterestDebt(), 0, "fronted debt should remain cleared");
    assertEq(programmableBorrower.borrowerPrincipal(), 0, "principal should be fully cleared");
    assertApproxEqAbs(programmableBorrower.borrowerInterestAccruedNow(), 0, 2, "live accrued interest should be cleared");
  }

  function testOnStartEpochRevertsForNonCDO() external {
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    programmableBorrower.onStartEpoch(0);
  }

  function testOnStopEpochRevertsForNonCDO() external {
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    programmableBorrower.onStopEpoch(0, false);
  }

  function testEmergencyExitVaultRevertsForNonOwnerOrManager() external {
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(revolvingBorrower);
    programmableBorrower.emergencyExitVault(0);
  }

  // ─── emergencyExitVault ───────────────────────────────────────────────

  function testEmergencyExitVaultFullRedeem() external {
    uint256 amount = 10_000 * oneScale;
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    uint256 morphoSharesBefore = morphoVault.balanceOf(address(programmableBorrower));
    assertGt(morphoSharesBefore, 0, "should have morpho shares");

    // Full redeem (shares=0 means all)
    programmableBorrower.emergencyExitVault(0);

    assertEq(morphoVault.balanceOf(address(programmableBorrower)), 0, "all shares should be redeemed");
    assertApproxEqAbs(
      underlying.balanceOf(address(programmableBorrower)),
      amount,
      2,
      "underlying should be on contract"
    );
  }

  function testEmergencyExitVaultPartialRedeem() external {
    uint256 amount = 10_000 * oneScale;
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    uint256 totalShares = morphoVault.balanceOf(address(programmableBorrower));
    uint256 halfShares = totalShares / 2;

    // Partial redeem
    programmableBorrower.emergencyExitVault(halfShares);

    assertApproxEqAbs(
      morphoVault.balanceOf(address(programmableBorrower)),
      totalShares - halfShares,
      1,
      "half shares should remain"
    );
  }

  // ─── Repay Waterfall ──────────────────────────────────────────────────

  function testRepayWaterfallClearsInterestThenPrincipal() external {
    // Setup: deposit, borrow, accrue interest, stop epoch (fronts borrower interest)
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 5_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    uint256 frontedDebt = programmableBorrower.borrowerInterestDebt();
    assertGt(frontedDebt, 0, "should have fronted debt");

    // Start new epoch so repaid funds go to Morpho
    _startEpochAndCheckPrices(1);

    // Borrow again to accrue more interest
    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(3_000 * oneScale);
    vm.warp(block.timestamp + 10 days);

    uint256 accruedInterest = programmableBorrower.borrowerInterestAccruedNow();
    uint256 principal = programmableBorrower.borrowerPrincipal();
    assertGt(accruedInterest, 0, "should have accrued interest");

    // Repay everything: should clear fronted debt, then accrued, then principal
    uint256 totalOwed = frontedDebt + accruedInterest + principal;
    deal(USDC, revolvingBorrower, totalOwed, true);

    vm.prank(revolvingBorrower);
    (uint256 interestPaid, uint256 principalPaid) = programmableBorrower.repay(totalOwed);

    assertEq(programmableBorrower.borrowerInterestDebt(), 0, "fronted debt not cleared");
    assertEq(programmableBorrower.borrowerInterestAccrued(), 0, "accrued interest not cleared");
    assertEq(programmableBorrower.borrowerPrincipal(), 0, "principal not cleared");
    assertApproxEqAbs(
      interestPaid,
      frontedDebt + accruedInterest,
      5,
      "interest paid should be total interest"
    );
    assertApproxEqAbs(principalPaid, principal, 5, "principal paid should match drawn");
  }

  function testRepayPartialCoversOnlyFrontedDebt() external {
    // Setup: create fronted debt via stop epoch
    uint256 amount = 10_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(5_000 * oneScale);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    uint256 frontedDebt = programmableBorrower.borrowerInterestDebt();
    uint256 principal = programmableBorrower.borrowerPrincipal();

    // Repay only half the fronted debt
    uint256 partialRepay = frontedDebt / 2;
    deal(USDC, revolvingBorrower, partialRepay, true);

    _startEpochAndCheckPrices(1);

    vm.prank(revolvingBorrower);
    (uint256 interestPaid, uint256 principalPaid) = programmableBorrower.repay(partialRepay);

    assertEq(interestPaid, partialRepay, "all repayment should go to interest");
    assertEq(principalPaid, 0, "no principal should be repaid");
    assertApproxEqAbs(
      programmableBorrower.borrowerInterestDebt(),
      frontedDebt - partialRepay,
      1,
      "remaining fronted debt incorrect"
    );
    assertEq(programmableBorrower.borrowerPrincipal(), principal, "principal should be unchanged");
  }

  // ─── depositDuringEpoch blocked ───────────────────────────────────────

  function testDepositDuringEpochBlockedForProgrammableBorrower() external {
    uint256 amount = 10_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    // Attempt mid-epoch deposit — should revert because PB is active
    deal(USDC, address(this), 1_000 * oneScale, true);
    underlying.approve(address(cdoEpoch), 1_000 * oneScale);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.depositDuringEpoch(1_000 * oneScale, address(aaTranche));
  }

  // ─── Multi-epoch cycle ────────────────────────────────────────────────

  function testMultiEpochBorrowRepayCarryForward() external {
    uint256 amount = 10_000 * oneScale;
    uint256 drawAmount = 4_000 * oneScale;

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    // Epoch 0: borrow
    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    uint256 priceAfterEpoch0 = cdoEpoch.virtualPrice(address(aaTranche));
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);
    uint256 priceAfterStop0 = cdoEpoch.virtualPrice(address(aaTranche));
    assertGt(priceAfterStop0, priceAfterEpoch0, "price should increase after epoch 0 stop");

    uint256 debt0 = programmableBorrower.borrowerInterestDebt();
    assertGt(debt0, 0, "should have debt from epoch 0");

    // Epoch 1: repay previous debt, borrow again
    _startEpochAndCheckPrices(1);

    deal(USDC, revolvingBorrower, debt0 + drawAmount, true);
    vm.prank(revolvingBorrower);
    programmableBorrower.repay(debt0);
    assertEq(programmableBorrower.borrowerInterestDebt(), 0, "debt should be cleared after repay");

    vm.prank(revolvingBorrower);
    programmableBorrower.borrow(drawAmount);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    _accrueMorphoVaultInterest();

    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);
    uint256 priceAfterStop1 = cdoEpoch.virtualPrice(address(aaTranche));
    assertGt(priceAfterStop1, priceAfterStop0, "price should increase after epoch 1 stop");

    uint256 debt1 = programmableBorrower.borrowerInterestDebt();
    assertGt(debt1, 0, "should have new debt from epoch 1");
  }

  function _startEpochAndCheckPrices(uint256 _epochNum) internal {
    if (cdoEpoch.epochEndDate() != 0) {
      vm.warp(block.timestamp + cdoEpoch.bufferPeriod() + 1);
    }

    uint256 aaPricePre = cdoEpoch.virtualPrice(address(aaTranche));
    uint256 bbPricePre = cdoEpoch.virtualPrice(address(bbTranche));

    vm.prank(manager);
    cdoEpoch.startEpoch();

    assertApproxEqAbs(
      cdoEpoch.virtualPrice(address(aaTranche)),
      aaPricePre,
      1,
      string(abi.encodePacked("AA price changed on start: ", _epochNum))
    );
    assertApproxEqAbs(
      cdoEpoch.virtualPrice(address(bbTranche)),
      bbPricePre,
      1,
      string(abi.encodePacked("BB price changed on start: ", _epochNum))
    );
  }

  function _accrueMorphoVaultInterest() internal {
    IMorpho blue = IMorpho(MORPHO_BLUE);
    for (uint256 i = 0; i < morphoVault.withdrawQueueLength(); i++) {
      blue.accrueInterest(blue.idToMarketParams(morphoVault.withdrawQueue(i)));
    }
  }

  function _programmableVaultAssets() internal view returns (uint256) {
    return morphoVault.convertToAssets(morphoVault.balanceOf(address(programmableBorrower)));
  }

  function _onePercentPerDayInterest(uint256 principal, uint256 elapsedDays) internal pure returns (uint256) {
    return principal * elapsedDays / 100;
  }
}

/// @notice Check fee backing and final prices through real programmable-borrower settlement.
contract ProgrammableBorrowerManagementFeeTest is Test {
  using stdStorage for StdStorage;

  address internal owner = makeAddr("owner");
  address internal manager = makeAddr("manager");
  address internal borrower = makeAddr("borrower");
  address internal lender = makeAddr("lender");
  MockEpochInvariantERC20 internal asset;
  MockEpochInvariantVault internal vault;
  IdleCDOEpochVariant internal cdo;
  IdleCreditVault internal strategy;
  ProgrammableBorrower internal facility;
  IdleCDOTranche internal aa;
  IdleCreditVaultImpliedPrice internal priceHelper;

  event BorrowerDebtWrittenOff(uint256 principalLoss, uint256 interestLoss);

  /// @notice Deploy the production contracts behind proxies with a 1% annual management fee.
  function setUp() public {
    vm.warp(1700000000);
    asset = new MockEpochInvariantERC20();
    vault = new MockEpochInvariantVault(address(asset));
    address admin = makeAddr("proxyAdmin");
    strategy = IdleCreditVault(address(new TransparentUpgradeableProxy(address(new IdleCreditVault()), admin, "")));
    strategy.initialize(address(asset), owner, manager, borrower, "Fee regression", 0);
    // These backing regressions exercise management fees after the launch exemption.
    stdstore.target(address(strategy)).sig(strategy.epochNumber.selector).checked_write(1);
    cdo = IdleCDOEpochVariant(address(new TransparentUpgradeableProxy(address(new IdleCDOEpochVariant()), admin, "")));
    cdo.initialize(0, address(asset), owner, owner, address(0), address(strategy), 100000);
    aa = IdleCDOTranche(cdo.AATranche());
    facility = ProgrammableBorrower(address(new TransparentUpgradeableProxy(address(new ProgrammableBorrower()), admin, "")));
    facility.initialize(address(vault), address(cdo), owner, manager, borrower, 10e18);
    priceHelper = new IdleCreditVaultImpliedPrice();

    vm.startPrank(owner);
    strategy.setWhitelistedCDO(address(cdo));
    strategy.setBorrower(address(facility));
    strategy.setMaxApr(0);
    cdo.setFeeParams(owner, 0, 100000, 1000);
    cdo.setIsInterestMinted(true);
    cdo.setIsProgrammableBorrower(true);
    vm.stopPrank();
    vm.prank(manager);
    cdo.setEpochParams(365 days, 0);
    deal(address(asset), lender, 1000e18, true);
    vm.prank(lender);
    asset.approve(address(cdo), type(uint256).max);
  }

  /// @notice Deposit 1,000 assets and optionally request withdrawal before starting the epoch.
  function _start(uint256 shares) internal {
    vm.prank(lender);
    cdo.depositAA(1000e18);
    vm.roll(block.number + 1);
    if (shares != 0) {
      vm.prank(lender);
      cdo.requestWithdraw(shares, address(aa));
    }
    vm.prank(manager);
    cdo.startEpoch();
  }

  /// @notice Settle at the scheduled end and check that the facility did not default.
  function _stop(bool close) internal {
    vm.warp(cdo.epochEndDate());
    vm.prank(manager);
    cdo.stopEpoch(0, close ? 1 : 0);
    assertFalse(cdo.defaulted(), "unexpected default");
    assertFalse(cdo.isEpochRunning(), "epoch still running");
  }

  /// @notice Match all remaining assets and borrower debt to the CDO's strategy-token backing.
  function _assertBacking() internal view {
    uint256 backing = facility.totalUnderlying() + facility.borrowerPrincipal() + facility.borrowerInterestOwedNow();
    assertApproxEqAbs(backing, strategy.balanceOf(address(cdo)), 1, "unaccounted fee backing");
    assertEq(cdo.unclaimedFees(), 0, "fees not settled");
  }

  /// @notice Earned vault yield and repaid borrower interest do not enter CDO backing before settlement.
  function test_unsettledProgrammableInterestStaysOutsideCDOBacking() external {
    vm.prank(owner);
    cdo.setFeeParams(owner, 10000, 100000, 1000);
    _start(0);
    uint256 backing = strategy.balanceOf(address(cdo));
    vm.prank(borrower);
    facility.borrow(100e18);
    vault.addGain(20e18);
    vm.warp(block.timestamp + 182.5 days);
    deal(address(asset), borrower, 105e18, true);
    vm.startPrank(borrower);
    asset.approve(address(facility), 105e18);
    facility.repay(0);
    vm.stopPrank();
    assertEq(facility.totalInterestDueNow(), 25e18, "20 vault yield plus 5 repaid interest");
    assertEq(strategy.balanceOf(address(cdo)), backing, "earned yield is still outside CDO backing");
    assertEq(cdo.virtualPrice(address(aa)), 0.995e18, "virtual price includes only elapsed management fees");
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.unclaimedFees(), 5e18, "checkpoint books only management fees");
    assertEq(strategy.balanceOf(address(cdo)), backing);
    assertEq(priceHelper.impliedVirtualPrice(address(aa)), 1.018e18, "projection includes net earned interest");
    _stop(false);
    assertEq(strategy.balanceOf(address(cdo)), backing + 25e18, "settlement realizes interest once");
    _assertBacking();
  }

  /// @notice The first programmable settlement waives both receipt and active management fees.
  function test_firstProgrammableEpochWaivesManagementFees() external {
    stdstore.target(address(strategy)).sig(strategy.epochNumber.selector).checked_write(uint256(0));
    _start(500e18);
    assertEq(cdo.pendingWithdrawFees(), 0);
    vault.addGain(100e18);
    vm.warp(cdo.epochEndDate());
    assertEq(priceHelper.impliedVirtualPrice(address(aa)), 1.1e18);
    _stop(false);
    _assertBacking();
    assertEq(strategy.epochNumber(), 1);
    assertEq(cdo.priceAA(), 1.1e18);
    assertEq(aa.balanceOf(owner), 0);
    vm.prank(lender);
    cdo.claimWithdrawRequest();
    assertEq(asset.balanceOf(lender), 550e18);
    vm.warp(block.timestamp + 365 days);
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.unclaimedFees(), 5.5e18);
  }

  /// @notice The upfront fee remains backed, and the pending lender receives its full yield share.
  function test_pendingManagementFeeIsBackedAndClaimable() external {
    _start(500e18);
    assertEq(cdo.pendingWithdrawFees(), 5e18);
    vault.addGain(100e18);
    uint256 pendingInterest = 100e18 * uint256(495) / 995;
    _stop(false);
    _assertBacking();
    assertEq(cdo.lastEpochInterest(), 100e18 - pendingInterest - 5e18);
    uint256 feeValue = aa.balanceOf(owner) * cdo.lastNAVAA() / aa.totalSupply();
    assertApproxEqAbs(feeValue, 10e18, 1, "wrong fee payment");
    vm.prank(lender);
    cdo.claimWithdrawRequest();
    // APR0 per-user rate rounding can leave less than one wei per unit of principal.
    assertApproxEqAbs(asset.balanceOf(lender), 495e18 + pendingInterest, 495, "wrong withdrawal payout");
  }

  /// @notice Consecutive draws leave both pending principal and the 3% reserve available for a monthly settlement.
  function testFullDrawFundsMonthlyWithdrawalInterest() external {
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 100000, 0);
    vm.startPrank(manager);
    facility.setBorrowerApr(36e18);
    cdo.setEpochParams(30 days, 0);
    vm.stopPrank();
    _start(100e18);
    assertEq(facility.availableToBorrow(), 870e18, "100 pending plus 30 reserve");

    vm.startPrank(borrower);
    facility.borrow(400e18);
    assertEq(facility.availableToBorrow(), 470e18, "reserve shrank after first draw");
    facility.borrow(0);
    vm.stopPrank();
    assertEq(facility.availableToBorrow(), 0, "reserve still borrowable");

    _stop(false);
    uint256 interest = 870e18 * 36 * uint256(30) / (100 * 365);
    vm.prank(lender);
    cdo.claimWithdrawRequest();
    assertApproxEqAbs(asset.balanceOf(lender), 100e18 + interest / 10, 100, "withdrawal payout");
  }

  /// @notice Active management fees continue to work when no withdrawals are pending.
  function test_noPendingWithdrawalsPreservesBacking() external {
    _start(0);
    vault.addGain(100e18);
    vm.warp(cdo.epochEndDate());
    assertEq(priceHelper.impliedVirtualPrice(address(aa)), 1.09e18);
    _stop(false);
    _assertBacking();
    assertEq(cdo.getContractValue(), 1100e18);
    assertEq(cdo.priceAA(), 1.09e18);
  }

  /// @notice Near-total withdrawals settle even when yield is below their upfront fee.
  function test_lowYieldNearTotalWithdrawalSettles() external {
    _start(1000e18 - 1000);
    vault.addGain(1e18);
    _stop(false);
    _assertBacking();
  }

  /// @notice Fee backing is restored even when the facility earns no interest.
  function test_zeroYieldPreservesBacking() external {
    _start(500e18);
    vm.warp(cdo.epochEndDate());
    assertEq(priceHelper.impliedVirtualPrice(address(aa)), 0.99e18);
    _stop(false);
    _assertBacking();
    assertEq(cdo.getContractValue(), 505e18);
    assertEq(cdo.priceAA(), 0.99e18);
  }

  /// @notice Close recalls the deducted withdrawal fee as well as all other facility assets.
  function test_closeRecallsAllFeeBacking() external {
    _start(500e18);
    vault.addGain(100e18);
    _stop(true);
    assertEq(cdo.epochDuration(), 0);
    assertEq(facility.totalUnderlying(), 0, "fee backing stranded at close");
    assertEq(asset.balanceOf(owner), 10e18, "wrong cash fees");
    assertEq(asset.balanceOf(address(strategy)), 1090e18);
  }

  /// @notice A literal one-unit realized gain is accounted in both normal and close settlement.
  function testFuzz_oneUnitInterestIsNotASentinel(bool close) external {
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 100000, 0);
    _start(500e18);
    vault.addGain(1);
    _stop(close);
    assertEq(cdo.lastEpochInterest(), 1, "realized interest treated as a sentinel");
    if (close) assertEq(facility.totalUnderlying(), 0);
    else _assertBacking();
  }

  /// @notice Legacy callers keep zero/one sentinels and explicit overrides without the new CDO getter.
  function testFuzz_legacySettlementWithoutProgrammableGetter(uint256 input, bool pending) external {
    input = bound(input, 0, 2);
    _start(pending ? 500e18 : 0);
    // Emulate an older CDO where this selector does not exist.
    vm.mockCallRevert(address(cdo), abi.encodeWithSignature("isProgrammableBorrower()"), bytes(""));
    uint256 suppliedInterest = input == 2 ? 100e18 : input;
    uint256 expectedInterest = input == 2 ? suppliedInterest : cdo.expectedEpochInterest();
    uint256 receiptInterest = pending && input == 2 ? (expectedInterest - 5e18) * 495 / 995 : 0;
    vm.prank(address(cdo));
    (uint256 settledInterest, uint256 settledFees) = strategy.prepareStopEpochWithApr0(suppliedInterest);
    assertEq(settledInterest, expectedInterest - receiptInterest);
    assertEq(settledFees, pending ? 5e18 : 0);
    assertEq(strategy.pendingWithdraws(), (pending ? 495e18 : 0) + receiptInterest);
    assertEq(strategy.apr0TotalPrincipal(), 0);
  }

  /// @notice Resolved zero/one amounts need neither the mode getter nor the legacy expected-interest fallback.
  function testFuzz_resolvedSettlementWithoutProgrammableGetter(bool oneUnit, bool pending) external {
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 100000, 0);
    _start(pending ? 500e18 : 0);
    vm.mockCallRevert(address(cdo), abi.encodeWithSignature("isProgrammableBorrower()"), bytes(""));
    vm.mockCallRevert(address(cdo), abi.encodeWithSignature("expectedEpochInterest()"), bytes(""));
    uint256 interest = oneUnit ? 1 : 0;
    vm.prank(address(cdo));
    (uint256 settledInterest, uint256 settledFees) = strategy.prepareStopEpochWithApr0(interest, true);
    assertEq(settledInterest, interest);
    assertEq(settledFees, 0);
    assertEq(strategy.pendingWithdraws(), pending ? 500e18 : 0);
    assertEq(strategy.apr0TotalPrincipal(), 0);
  }

  /// @notice Both settlement selectors retain the CDO-only authorization check.
  function test_settlementOverloadsOnlyCDO() external {
    vm.expectRevert(NotAllowed.selector);
    strategy.prepareStopEpochWithApr0(0);
    vm.expectRevert(NotAllowed.selector);
    strategy.prepareStopEpochWithApr0(0, false);
    vm.expectRevert(NotAllowed.selector);
    strategy.prepareStopEpochWithApr0(1, true);
  }

  /// @notice Pending fee backing does not increase the real borrower's contractual debt.
  function test_feeBackingDoesNotIncreaseBorrowerDebt() external {
    _start(500e18);
    vm.prank(borrower);
    facility.borrow(100e18);
    _stop(false);
    _assertBacking();
    assertEq(facility.borrowerPrincipal(), 100e18);
    assertEq(facility.borrowerInterestDebt(), 10e18);
  }

  /// @notice Projected active prices match settlement with zero, low, and ordinary realized yield.
  function testFuzz_impliedPriceMatchesSettlement(uint256 gain, bool performanceFee) external {
    gain = bound(gain, 0, 100e18);
    if (performanceFee) {
      vm.prank(owner);
      cdo.setFeeParams(owner, 10000, 100000, 1000);
    }
    _start(500e18);
    vault.addGain(gain);
    vm.warp(cdo.epochEndDate());
    uint256 projectedPrice = priceHelper.impliedVirtualPrice(address(aa));
    // Settlement skims raw underlying before splitting interest between active LPs and pending receipts.
    asset.mint(address(cdo), 1e18);
    assertEq(priceHelper.impliedVirtualPrice(address(aa)), projectedPrice, "raw underlying changed the projection");
    _stop(false);
    _assertBacking();
    assertEq(projectedPrice, cdo.priceAA(), "implied price differs from settlement");
  }

  /// @notice The helper uses interest already earned without prorating it again mid-epoch.
  function test_impliedPriceUsesActualMidEpochInterest() external {
    _start(500e18);
    vault.addGain(2e18);
    vm.warp(block.timestamp + 182.5 days);
    uint256 pendingInterest = 2e18 * uint256(495) / 995;
    uint256 expectedPrice = (500e18 + 2e18 - pendingInterest - 2.5e18) * 1e18 / 500e18;
    assertEq(priceHelper.impliedVirtualPrice(address(aa)), expectedPrice);
  }

  /// @notice Both tranche projections preserve the adaptive yield split and NAV-based fee allocation.
  function test_impliedPricesMatchSettlementWithBothTranches() external {
    vm.startPrank(owner);
    cdo.setBBDepositEnabled(true);
    cdo.setIsAYSActive(true);
    cdo.setFeeParams(owner, 10000, 100000, 1000);
    vm.stopPrank();
    address juniorLender = makeAddr("juniorLender");
    deal(address(asset), juniorLender, 100e18, true);
    vm.startPrank(juniorLender);
    asset.approve(address(cdo), 100e18);
    cdo.depositBB(100e18);
    vm.stopPrank();
    _start(500e18);
    vault.addGain(100e18);
    vm.warp(cdo.epochEndDate());
    uint256 seniorPrice = priceHelper.impliedVirtualPrice(address(aa));
    uint256 juniorPrice = priceHelper.impliedVirtualPrice(cdo.BBTranche());
    _stop(false);
    _assertBacking();
    assertEq(seniorPrice, cdo.priceAA());
    assertEq(juniorPrice, cdo.priceBB());
  }

  /// @notice A retryable liquidity failure rolls back fee and APR0 settlement before a successful retry.
  function test_feeSettlementRollsBackWhenVaultLiquidityIsUnavailable() external {
    _start(500e18);
    vault.addGain(100e18);
    vault.setWithdrawLimit(0);
    vm.warp(cdo.epochEndDate());
    vm.prank(manager);
    vm.expectRevert(StopEpochVaultLiquidityUnavailable.selector);
    cdo.stopEpoch(0, 0);
    assertTrue(cdo.isEpochRunning());
    assertTrue(facility.epochAccountingActive());
    assertEq(cdo.pendingWithdrawFees(), 5e18);
    assertEq(cdo.unclaimedFees(), 0);
    assertEq(strategy.apr0TotalPrincipal(), 495e18);
    assertEq(strategy.pendingWithdraws(), 495e18);
    vault.setWithdrawLimit(type(uint256).max);
    _stop(false);
    _assertBacking();
  }

  /// @notice Fee principal cancels out of the APR cap, including its exact one-unit boundary.
  function testFuzz_feeBackingDoesNotChangeMaxAprLimit(bool aboveCap) external {
    vm.prank(owner);
    strategy.setMaxApr(10e18);
    _start(500e18);
    // 99.5 earnings split into 49.5 for pending receipts and exactly 50 for active NAV.
    vault.addGain(99.5e18 + (aboveCap ? 1 : 0));
    if (aboveCap) {
      vm.warp(cdo.epochEndDate());
      vm.prank(manager);
      vm.expectRevert(NotAllowed.selector);
      cdo.stopEpoch(0, 0);
      assertTrue(cdo.isEpochRunning());
    } else {
      _stop(false);
      _assertBacking();
    }
  }

  /// @notice Changing the fee rate mid-epoch preserves both fee backing and projected pricing.
  function test_feeChangeDuringEpochPreservesBackingAndPrice() external {
    _start(500e18);
    vm.warp(block.timestamp + 182.5 days);
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 100000, 2000);
    vault.addGain(100e18);
    vm.warp(cdo.epochEndDate());
    uint256 projectedPrice = priceHelper.impliedVirtualPrice(address(aa));
    _stop(false);
    _assertBacking();
    assertEq(projectedPrice, cdo.priceAA());
  }

  /// @notice Explicit losses haircut pending receipts and active fee shares without losing backing.
  function test_explicitLossWithManagementFeesPreservesBacking() external {
    _start(500e18);
    vault.applyLoss(100e18);
    vm.warp(cdo.epochEndDate());
    vm.prank(manager);
    cdo.stopEpochWithDuration(0, 0, 365 days, 100e18);
    assertFalse(cdo.defaulted());
    _assertBacking();
    assertEq(cdo.getContractValue(), 454.5e18);
    vm.prank(lender);
    cdo.claimWithdrawRequest();
    assertEq(asset.balanceOf(lender), 445.5e18);
  }

  /// @notice An ERC4626-only loss reduces lender claims while the full draw continues to accrue interest.
  function test_erc4626OnlyLossPreservesBorrowerPrincipal() external {
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 100000, 0);
    _start(500e18);
    vm.prank(borrower);
    facility.borrow(200e18);
    vault.applyLoss(60e18);
    vm.warp(cdo.epochEndDate());
    assertEq(facility.vaultLoss(), 60e18);
    assertEq(facility.borrowerInterestAccruedNow(), 20e18);

    // Earned interest covers 20 of the 60 vault loss. Active and pending lenders each bear 20.
    vm.prank(manager);
    cdo.stopEpochWithDuration(0, 0, 365 days, 40e18);
    assertFalse(cdo.defaulted());
    assertEq(cdo.getContractValue(), 480e18);
    vm.prank(lender);
    cdo.claimWithdrawRequest();
    assertEq(asset.balanceOf(lender), 480e18);
    assertEq(facility.borrowerPrincipal(), 200e18);
    assertEq(facility.borrowerInterestDebt(), 20e18);

    vm.prank(manager);
    cdo.startEpoch();
    _stop(false);
    assertEq(facility.borrowerInterestDebt(), 40e18, "second year earns 20 on the full draw");
  }

  /// @notice Settling with an explicit loss credits measured yield and allows writing off borrower debt in the buffer.
  /// @param vaultGains True to combine an ERC4626 gain with the loan loss; false to include an ERC4626 loss.
  function testFuzz_explicitLossSettlesYieldAndWriteOffUpdatesBorrowerLedger(bool vaultGains) external {
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 100000, 0);
    _start(500e18);
    vm.prank(borrower);
    facility.borrow(200e18);
    if (vaultGains) vault.addGain(80e18);
    else vault.applyLoss(60e18);
    vm.warp(cdo.epochEndDate());
    assertEq(facility.totalInterestDueNow(), vaultGains ? 100e18 : 0);

    vm.startPrank(manager);
    vm.expectRevert(NotAllowed.selector);
    facility.writeOffBorrowerDebt(110e18, 0);
    vm.expectRevert(NotAllowed.selector);
    cdo.stopEpochWithDuration(0, 1, 365 days, 110e18);
    vm.expectRevert(NotAllowed.selector);
    cdo.stopEpochWithDuration(0, 2, 365 days, 110e18);
    cdo.stopEpochWithDuration(0, 0, 365 days, vaultGains ? 110e18 : 150e18);
    vm.stopPrank();

    vm.prank(borrower);
    vm.expectRevert(NotAllowed.selector);
    facility.writeOffBorrowerDebt(110e18, 0);

    vm.startPrank(manager);
    vm.expectRevert(InvalidAmount.selector);
    facility.writeOffBorrowerDebt(0, 0);
    vm.expectRevert(InvalidAmount.selector);
    facility.writeOffBorrowerDebt(200e18 + 1, 0);
    vm.expectRevert(InvalidAmount.selector);
    facility.writeOffBorrowerDebt(0, 20e18 + 1);
    vm.expectEmit(false, false, false, true, address(facility));
    emit BorrowerDebtWrittenOff(110e18, 0);
    facility.writeOffBorrowerDebt(110e18, 0);
    vm.stopPrank();

    uint256 half = vaultGains ? 495e18 : 425e18;
    assertFalse(cdo.defaulted());
    assertFalse(cdo.isEpochRunning());
    assertEq(cdo.lastEpochInterest(), vaultGains ? 50e18 : 0);
    assertEq(cdo.getContractValue(), half);
    vm.prank(lender);
    cdo.claimWithdrawRequest();
    assertEq(asset.balanceOf(lender), half);
    assertEq(facility.borrowerPrincipal(), 90e18);
    assertEq(facility.borrowerInterestDebt(), 20e18);
    _assertBacking();

    vm.prank(manager);
    cdo.startEpoch();
    _stop(false);
    assertEq(facility.borrowerInterestDebt(), 29e18, "second year earns 9 on the remaining 90");
    assertEq(cdo.getContractValue(), half + 9e18);
    _assertBacking();
  }

  /// @notice A full write-off between epochs clears principal, settled debt, and buffer accrual dust so borrower can rotate.
  function test_fullBorrowerWriteOffInBufferAllowsBorrowerRotation() external {
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 100000, 0);
    _start(0);
    vm.prank(borrower);
    facility.borrow(200e18);
    _stop(false);
    assertEq(facility.borrowerInterestDebt(), 20e18);

    vm.prank(manager);
    cdo.startEpoch();
    vm.warp(cdo.epochEndDate());
    vm.prank(manager);
    cdo.stopEpochWithDuration(0, 0, 365 days, 240e18);

    vm.warp(block.timestamp + 1 hours);
    vm.prank(manager);
    vm.expectEmit(false, false, false, true, address(facility));
    emit BorrowerDebtWrittenOff(200e18, 40e18);
    facility.writeOffBorrowerDebt(200e18, 40e18);

    assertEq(facility.borrowerPrincipal(), 0);
    assertEq(facility.borrowerInterestDebt(), 0);
    assertEq(facility.borrowerInterestAccrued(), 0);
    assertEq(cdo.getContractValue(), 800e18);
    _assertBacking();

    address newBorrower = makeAddr("newBorrower");
    vm.prank(owner);
    facility.setBorrower(newBorrower);
    assertEq(facility.borrower(), newBorrower);
  }

  /// @notice A measured one-unit gain is paid before the draw is written off and does not trigger a recall.
  function test_explicitLoanLossSettlesOneUnitOfYield() external {
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 100000, 0);
    vm.prank(manager);
    facility.setBorrowerApr(0);
    _start(0);
    vm.prank(borrower);
    facility.borrow(100e18);
    vault.addGain(1);
    vm.warp(cdo.epochEndDate());
    assertEq(facility.totalInterestDueNow(), 1);

    vm.startPrank(manager);
    cdo.stopEpochWithDuration(0, 0, 365 days, 100e18);
    facility.writeOffBorrowerDebt(100e18, 0);
    vm.stopPrank();

    assertFalse(cdo.defaulted());
    assertEq(cdo.epochDuration(), 365 days);
    assertEq(facility.borrowerPrincipal(), 0);
    assertEq(cdo.lastEpochInterest(), 1);
    assertEq(cdo.getContractValue(), 900e18 + 1);
    _assertBacking();
  }

  /// @notice A programmable loss with no pending fees resolves literal zero and preserves management fees.
  function test_explicitLossWithoutPendingFeesSettlesZeroInterest() external {
    _start(0);
    vault.applyLoss(100e18);
    vm.warp(cdo.epochEndDate());
    assertEq(facility.totalInterestDueNow(), 0);
    vm.prank(manager);
    cdo.stopEpochWithDuration(0, 0, 365 days, 100e18);
    assertFalse(cdo.defaulted());
    assertFalse(cdo.isEpochRunning());
    assertEq(cdo.lastEpochInterest(), 0);
    assertEq(cdo.getContractValue(), 900e18);
    assertGt(aa.balanceOf(owner), 0, "management fee shares were not issued");
    _assertBacking();
  }

  /// @notice The active position and pending receipt each have a net claim of 495 at this default.
  function test_defaultRecoveryAfterFailedFeeSettlement() external {
    _start(500e18);
    vault.applyLoss(600e18);
    vm.warp(cdo.epochEndDate());
    vm.prank(manager);
    cdo.stopEpoch(0, 0);
    assertTrue(cdo.defaulted());
    assertFalse(facility.epochAccountingActive());
    assertEq(cdo.expectedEpochInterest(), 5e18);
    assertEq(strategy.pendingWithdraws(), 495e18);
    vm.prank(manager);
    facility.emergencyExitVault(0);
    vm.prank(owner);
    facility.rescueTokens(address(asset), address(this), 400e18);
    asset.approve(address(strategy), 400e18);
    vm.prank(manager);
    cdo.finalizeDefault(400e18, address(this));
    uint256 recoveryPrice = 400e18 * uint256(1e18) / 990e18;
    assertEq(cdo.unclaimedFees(), 0);
    assertEq(cdo.managementFee(), 0);
    assertEq(cdo.getContractValue(), 495 * recoveryPrice);
    vm.prank(lender);
    cdo.claimWithdrawRequest();
    assertEq(asset.balanceOf(lender), 495 * recoveryPrice);
  }

  /// @notice Restored fee principal is not recognized as fresh yield in the following epoch.
  function test_feeBackingDoesNotBecomeNextEpochInterest() external {
    _start(500e18);
    vault.addGain(100e18);
    _stop(false);
    _assertBacking();
    uint256 backing = strategy.balanceOf(address(cdo));
    vm.prank(manager);
    cdo.startEpoch();
    _stop(false);
    _assertBacking();
    assertEq(cdo.lastEpochInterest(), 0);
    assertEq(strategy.balanceOf(address(cdo)), backing);
  }

  /// @notice Vary withdrawal size, fee rate, realized yield and close mode while conserving assets.
  function testFuzz_feeBackingAcrossWithdrawalsAndClose(uint256 shares, uint256 rate, uint256 gain, bool close) external {
    shares = bound(shares, 0, 1000e18 - 1000);
    rate = bound(rate, 0, 2000);
    gain = bound(gain, 0, 100e18);
    vm.prank(owner);
    cdo.setFeeParams(owner, 10000, 100000, rate);
    _start(shares);
    vault.addGain(gain);
    _stop(close);
    if (close) {
      assertEq(facility.totalUnderlying(), 0);
      assertEq(asset.balanceOf(address(strategy)) + asset.balanceOf(owner), 1000e18 + gain);
    } else {
      _assertBacking();
    }
  }
}
