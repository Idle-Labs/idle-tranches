// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.10;

import "./TestIdleCDOLossMgmt.sol";

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {
  ITransparentUpgradeableProxy,
  TransparentUpgradeableProxy
} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import {IdleCreditVault} from "../../contracts/strategies/idle/IdleCreditVault.sol";
import {IdleCDOCreditVault} from "../../contracts/IdleCDOCreditVault.sol";
import {IdleCDOEpochVariant} from "../../contracts/IdleCDOEpochVariant.sol";
import {IdleCDOEpochVariantPrefunded} from "../../contracts/IdleCDOEpochVariantPrefunded.sol";
import {IdleCreditVaultImpliedPrice} from "../../contracts/IdleCreditVaultImpliedPrice.sol";
import {TranchesChainlinkOracle} from "../../contracts/strategies/morpho/TranchesChainlinkOracle.sol";
import {IERC20Detailed} from "../../contracts/interfaces/IERC20Detailed.sol";
import {IKeyring} from "../../contracts/interfaces/keyring/IKeyring.sol";
import {KeyringIdleWhitelist, RedStoneSanctionsOracle} from "../../contracts/KeyringIdleWhitelist.sol";

error NotAllowed();
error NotAuthorized();
error Default();
error Is0();

interface ILegacyCreditVaultApr {
  /// @notice Call the removed one-argument APR selector to verify it reverts.
  /// @param _apr scaled APR
  function setApr(uint256 _apr) external;
}

contract NonProgrammableBorrower {}

contract TestIdleCreditVault is TestIdleCDOLossMgmt {
  using stdStorage for StdStorage;

  uint256 internal constant FORK_BLOCK = 18678289;
  uint256 internal constant ONE_TRANCHE = 1e18;
  address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
  string internal constant borrowerName = 'testBorrower';
  address internal manager = makeAddr('manager');
  address internal borrower = makeAddr('borrower');

  address internal defaultUnderlying = USDC;
  IdleCDOEpochVariant internal cdoEpoch;
  IdleCDOCreditVault internal creditVaultBase;
  uint256 internal initialProvidedApr = 10e18;

  event AccrueInterest(uint256 interest, uint256 fees);
  event BorrowerDefault(uint256 payment);
  event Unpaused(address user);

  function setUp() public override {
    vm.createSelectFork("mainnet", FORK_BLOCK);
    super.setUp();
  }

  function _deployCDO() internal override returns (IdleCDO _cdo) {
    _cdo = IdleCDO(address(new IdleCDOEpochVariant()));
  }

  function _deployStrategy(address _owner) internal override returns (address _strategy, address _underlying) {
    _underlying = defaultUnderlying;
    strategy = new IdleCreditVault();
    strategyToken = IERC20Detailed(address(strategy));
    _strategy = address(strategy);

    stdstore.target(_strategy).sig(strategy.token.selector).checked_write(address(0));
    IdleCreditVault(_strategy).initialize(_underlying, _owner, manager, borrower, borrowerName, initialProvidedApr);
  }

  function _deployLocalContracts() internal override returns (IdleCDO _cdo) {
    // We modified only the initial apr split ratio
    address _owner = address(0xdeadbad);
    address _rebalancer = address(0xbaddead);
    (address _strategy, address _underlying) = _deployStrategy(_owner);
    
    // deploy idleCDO and tranches
    _cdo = _deployCDO();
    stdstore.target(address(_cdo)).sig(_cdo.token.selector).checked_write(address(0));
    _cdo.initialize(
      0,
      _underlying,
      address(this), // governanceFund,
      _owner, // owner,
      _rebalancer, // rebalancer,
      _strategy, // strategyToken
      100000 // apr split: 100000 is 100% to AA
    );

    vm.startPrank(_owner);
    _cdo.setIsAYSActive(true);
    IdleCDOEpochVariant(address(_cdo)).setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 0);
    vm.stopPrank();

    _postDeploy(address(_cdo), _owner);
  }

  function _postDeploy(address _cdo, address _owner) internal override {
    vm.prank(_owner);
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    cv.setWhitelistedCDO(_cdo);
    creditVaultBase = IdleCDOCreditVault(_cdo);
    /// borrower must approve CDO to withdraw funds
    vm.prank(borrower);
    IERC20Detailed(defaultUnderlying).approve(_cdo, type(uint256).max);
    cdoEpoch = IdleCDOEpochVariant(_cdo);
    uint256 epochDuration = 36.5 days;
    uint256 buffer = 5 days;
    // For testing let's support both tranches with AYS
    vm.startPrank(_owner);
    cdoEpoch.setBBDepositEnabled(true);
    cdoEpoch.setIsAYSActive(true);
    cdoEpoch.setInstantWithdrawParams(3 days, 1.5e18, false);
    cdoEpoch.setEpochParams(epochDuration, buffer); // set this to have an epoch during 1/10 of the year
    cdoEpoch.setKeyringParams(address(0), 0); // deactivate keyring
    vm.stopPrank();

    // we set the apr again manually for tests because we changed epoch params
    // scaled by the buffer period
    vm.startPrank(cv.manager());
    cv.setAprs(initialProvidedApr, _scaleAprWithBuffer(initialProvidedApr));
    vm.stopPrank();
  }

  function _scaleAprWithBuffer(uint256 _apr) internal view returns (uint256) {
    uint256 _duration = cdoEpoch.epochDuration();
    return _apr * (_duration + cdoEpoch.bufferPeriod()) / _duration;
  }

  /// @notice Credit vaults do not use the legacy IdleCDO harvest path.
  /// @dev Deposits are already invested directly, so inherited harvest-based tests only need a no-op hook.
  function _cdoHarvest(bool _skipRewards) internal pure override {
    _skipRewards;
  }

  function _donateToken(address to, uint256 amount) internal override {
    deal(defaultUnderlying, to, amount);
  }

  function _createLoss(uint256 _loss) internal override {
    // NOTE: this will decrease tranche prices but not the strategy price so no 
    // automatic default can be triggered
    uint256 loss = cdoEpoch.getContractValue() * _loss / FULL_ALLOC;
    _simulateStrategyTokenLoss(loss);
  }

  /// @notice Simulate a loss of strategy tokens held by the CDO while preserving total supply.
  function _simulateStrategyTokenLoss(uint256 loss) internal {
    address position = address(strategyToken);
    uint256 bal = strategyToken.balanceOf(address(cdoEpoch));
    require(bal >= loss, "test: loss is too large");
    deal(position, address(cdoEpoch), bal - loss);
    deal(position, address(this), strategyToken.balanceOf(address(this)) + loss);
  }

  /// @notice Calculate tranche prices after assigning a loss to BB before AA.
  /// @param loss realized active NAV loss
  /// @return expectedAAPrice AA price after the waterfall
  /// @return expectedBBPrice BB price after the waterfall
  function _expectedBBFirstPrices(uint256 loss) internal view returns (uint256 expectedAAPrice, uint256 expectedBBPrice) {
    uint256 aaNAV = cdoEpoch.lastNAVAA();
    uint256 bbNAV = cdoEpoch.lastNAVBB();
    uint256 bbLoss = loss < bbNAV ? loss : bbNAV;
    aaNAV -= loss - bbLoss;
    bbNAV -= bbLoss;
    uint256 aaSupply = AAtranche.totalSupply();
    uint256 bbSupply = BBtranche.totalSupply();
    expectedAAPrice = aaSupply == 0 ? ONE_SCALE : aaNAV * ONE_TRANCHE / aaSupply;
    expectedBBPrice = bbSupply == 0 ? ONE_SCALE : bbNAV * ONE_TRANCHE / bbSupply;
  }

  function _toggleEpoch(bool _start, uint256 newApr, uint256 funds) internal {
    IdleCDOEpochVariant _vault = IdleCDOEpochVariant(address(idleCDO));
    address _owner = IdleCreditVault(_vault.strategy()).manager();
    vm.startPrank(_owner); 
    if (_start) {
      if (_vault.epochEndDate() != 0) {
        vm.warp(block.timestamp + _vault.bufferPeriod() + 1);
      }
      _vault.startEpoch();
    } else {
      deal(defaultUnderlying, borrower, funds);
      vm.warp(_vault.epochEndDate() + 1);
      uint256 pendingFees = _vault.pendingWithdrawFees();
      uint256 expectedInterest = _vault.expectedEpochInterest();
      uint256 netExpected = expectedInterest;
      if (netExpected > pendingFees) {
        netExpected -= pendingFees;
      } else {
        netExpected = 0;
      }
      uint256 fees = _vault.fee() * netExpected / FULL_ALLOC;
      uint256 pendingWithdraws = IdleCreditVault(address(strategy)).pendingWithdraws();
      vm.expectEmit(address(_vault));
      if (funds < expectedInterest + pendingWithdraws) {
        emit BorrowerDefault(expectedInterest + pendingWithdraws);
      } else {
        emit AccrueInterest(expectedInterest, fees + pendingFees);
      }
      _vault.stopEpoch(newApr, 0);
    }
    vm.stopPrank(); 
  }

  function _getInstantFunds() internal {
    deal(defaultUnderlying, borrower, IdleCreditVault(address(strategy)).pendingInstantWithdraws());
    vm.prank(manager);
    cdoEpoch.getInstantWithdrawFunds();
  }

  /// @notice Request and claim one active tranche after default finalization.
  /// @param _user active tranche holder
  /// @param _tranche tranche token to redeem
  /// @return payout recovered underlying paid to the user
  function _claimRecoveredTranche(address _user, address _tranche) internal returns (uint256 payout) {
    uint256 balancePre = underlying.balanceOf(_user);
    vm.startPrank(_user);
    cdoEpoch.requestWithdraw(0, _tranche);
    cdoEpoch.claimWithdrawRequest();
    vm.stopPrank();
    payout = underlying.balanceOf(_user) - balancePre;
  }

  /// @notice Compare finalized AA/BB active NAV against independent interest-inclusive bases.
  /// @param _exp fuzz scenario values and finalized recovery price
  function _assertActiveRecoveryModel(DefaultRecoveryFuzzState memory _exp) internal view {
    uint256 activeFinalNAV = _exp.activeBasis * _exp.recoveryPrice / ONE_TRANCHE;
    uint256 expectedBB = _exp.activeBBBasis * _exp.recoveryPrice / ONE_TRANCHE;
    uint256 activeAABasis = _exp.activeBasis - _exp.activeBBBasis;
    uint256 checkpointBB = _exp.activeBBBasis * _exp.savedAA / activeAABasis;
    uint256 checkpointTotal = _exp.savedAA + checkpointBB;
    uint256 splitPrecisionBound = 3;
    if (activeFinalNAV > checkpointTotal) {
      splitPrecisionBound += (activeFinalNAV - checkpointTotal) / FULL_ALLOC;
    }

    assertEq(cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB(), activeFinalNAV, 'active recovery is not conserved');
    assertApproxEqAbs(cdoEpoch.lastNAVBB(), expectedBB, splitPrecisionBound, 'BB recovery does not match the independent model');
    assertApproxEqAbs(cdoEpoch.lastNAVAA(), activeFinalNAV - expectedBB, splitPrecisionBound, 'AA recovery does not match the independent model');
  }

  /// @notice Claim one pending receipt and compare it with the common finalized recovery ratio.
  /// @param _user pending receipt holder
  /// @param _basis request-time claim basis
  /// @param _recoveryPrice finalized common recovery ratio
  /// @return payout recovered underlying paid to the user
  function _claimPendingRecovery(address _user, uint256 _basis, uint256 _recoveryPrice)
    internal
    returns (uint256 payout)
  {
    uint256 balancePre = underlying.balanceOf(_user);
    vm.prank(_user);
    cdoEpoch.claimWithdrawRequest();
    payout = underlying.balanceOf(_user) - balancePre;
    assertEq(
      payout,
      _basis * _recoveryPrice / ONE_TRANCHE,
      'pending receipt does not use the common recovery ratio'
    );
  }

  /// @notice Claim every fuzzed recovery position and assert reserve conservation.
  /// @param _exp fuzz scenario values and finalized recovery price
  /// @param _users active and pending recovery holders
  /// @param _pendingFirst true to claim pending receipts before active positions
  function _assertDefaultRecoveryClaims(
    DefaultRecoveryFuzzState memory _exp,
    DefaultRecoveryUsers memory _users,
    bool _pendingFirst
  ) internal {
    DefaultRecoveryClaimState memory claims;
    // Active claims redeem exact tranche NAV; only aggregate recovery and receipt rounding remain.
    uint256 priceDustBound = 12;
    claims.expectedAAPayout = cdoEpoch.lastNAVAA();
    claims.expectedBBPayout = cdoEpoch.lastNAVBB();
    if (_pendingFirst) {
      claims.pendingAAPayout = _claimPendingRecovery(_users.pendingAA, _exp.pendingBasisAA, _exp.recoveryPrice);
      claims.pendingBBPayout = _claimPendingRecovery(_users.pendingBB, _exp.pendingBasisBB, _exp.recoveryPrice);
      claims.activeAAPayout = _claimRecoveredTranche(_users.activeAA, address(AAtranche));
      claims.activeBBPayout = _claimRecoveredTranche(_users.activeBB, address(BBtranche));
    } else {
      claims.activeBBPayout = _claimRecoveredTranche(_users.activeBB, address(BBtranche));
      claims.activeAAPayout = _claimRecoveredTranche(_users.activeAA, address(AAtranche));
      claims.pendingBBPayout = _claimPendingRecovery(_users.pendingBB, _exp.pendingBasisBB, _exp.recoveryPrice);
      claims.pendingAAPayout = _claimPendingRecovery(_users.pendingAA, _exp.pendingBasisAA, _exp.recoveryPrice);
    }

    assertEq(claims.activeAAPayout, claims.expectedAAPayout, 'active AA recovery payout is wrong');
    assertEq(claims.activeBBPayout, claims.expectedBBPayout, 'active BB recovery payout is wrong');
    uint256 totalPayout =
      claims.pendingAAPayout +
      claims.pendingBBPayout +
      claims.activeAAPayout +
      claims.activeBBPayout;
    uint256 remainingReserve = IdleCreditVault(address(strategy)).defaultRecoveryReserve();
    assertEq(totalPayout + remainingReserve, _exp.recovered, 'recovery cash is not conserved');
    assertEq(
      underlying.balanceOf(address(strategy)),
      remainingReserve,
      'strategy cash does not match the remaining recovery reserve'
    );
    assertLe(remainingReserve, priceDustBound, 'excess recovery dust is too large');
  }

  function testContractSize() public pure {
    bytes memory runtime0 = type(IdleCDOCreditVault).runtimeCode;
    console2.log("base size", runtime0.length);
    bytes memory runtime = type(IdleCDOEpochVariant).runtimeCode;
    assertLe(runtime.length, 24_576, "IdleCDOEpochVariant deployed bytecode too large");
    console2.log('size ', runtime.length);
  }

  /// @notice Empty tranche previews remain usable before either tranche has issued shares.
  function testEmptyTrancheWithdrawalPreview() external view {
    assertEq(cdoEpoch.maxWithdrawable(address(this), address(AAtranche)), 0);
    assertEq(cdoEpoch.maxWithdrawable(address(this), address(BBtranche)), 0);
  }

  /// @notice Ordinary AA/BB deposits and receipt principal use exact NAV, including with AYS enabled.
  function testFuzzExactNAVDepositAndWithdrawal(bool isAA, uint256 assets) external {
    assets = bound(assets, ONE_SCALE, 10_000_000 * ONE_SCALE);
    idleCDO.depositAA(1_000 * ONE_SCALE);
    idleCDO.depositBB(1_000 * ONE_SCALE);
    _toggleEpoch(true, 0, 0);
    _toggleEpoch(false, initialProvidedApr, _expectedFundsEndEpoch());

    IERC20 tranche = IERC20(isAA ? address(AAtranche) : address(BBtranche));
    uint256 nav = isAA ? cdoEpoch.lastNAVAA() : cdoEpoch.lastNAVBB();
    uint256 expectedShares = assets * tranche.totalSupply() / nav;
    address entrant = makeAddr('precisionEntrant');
    deal(address(underlying), entrant, assets, true);
    vm.startPrank(entrant);
    underlying.approve(address(cdoEpoch), assets);
    uint256 shares = isAA ? cdoEpoch.depositAA(assets) : cdoEpoch.depositBB(assets);
    vm.stopPrank();
    assertEq(shares, expectedShares, 'deposit over-minted against rounded price');
    assertEq(tranche.balanceOf(entrant), expectedShares, 'entrant shares');

    uint256 principal = shares * (nav + assets) / tranche.totalSupply();
    assertApproxEqAbs(principal, assets, 1, 'round trip loses more than one underlying unit');
    uint256 preview = cdoEpoch.maxWithdrawable(entrant, address(tranche));
    uint256 backing = strategyToken.balanceOf(address(cdoEpoch));
    vm.roll(block.number + 1);
    vm.prank(entrant);
    uint256 receipt = cdoEpoch.requestWithdraw(shares, address(tranche));
    assertEq(receipt, preview, 'receipt differs from preview');
    assertEq(backing - strategyToken.balanceOf(address(cdoEpoch)), principal, 'withdrawal principal rounded twice');
    assertEq(cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB(), cdoEpoch.getContractValue(), 'tranche NAV conservation');
  }

  function testCantReinitialize() external override {
    vm.expectRevert(bytes("Initializable: contract is already initialized"));
    IdleCreditVault(address(strategy)).initialize(defaultUnderlying, address(1), manager, borrower, borrowerName, 1e18);
  }

  function testLazyInitializeDefaultRecoveryForUpgradedStrategy() external {
    IdleCreditVault creditVault = IdleCreditVault(address(strategy));
    idleCDO.depositAA(10_000 * ONE_SCALE);
    stdstore.target(address(creditVault)).sig(creditVault.defaultRecoveryInitialized.selector).checked_write(false);
    stdstore.target(address(creditVault)).sig(creditVault.canTransfer.selector).checked_write(true);

    cdoEpoch.requestWithdraw(0, address(AAtranche));
    assertTrue(creditVault.defaultRecoveryInitialized(), 'new request should initialize recovery lazily');
    assertFalse(creditVault.canTransfer(), 'lazy initialization should clear the legacy transfer flag');
  }

  function testStrategyUpgradeDoesNotRequireUpgradeAndCall() external {
    address strategyOwner = makeAddr('upgradeStrategyOwner');
    IdleCreditVault oldImplementation = new IdleCreditVault();
    ProxyAdmin proxyAdmin = new ProxyAdmin();
    bytes memory initializeData = abi.encodeWithSelector(
      IdleCreditVault.initialize.selector,
      defaultUnderlying,
      strategyOwner,
      manager,
      borrower,
      borrowerName,
      initialProvidedApr
    );
    ITransparentUpgradeableProxy proxy = ITransparentUpgradeableProxy(address(new TransparentUpgradeableProxy(
      address(oldImplementation),
      address(proxyAdmin),
      initializeData
    )));
    IdleCreditVault proxiedStrategy = IdleCreditVault(address(proxy));
    IdleCreditVault newImplementation = new IdleCreditVault();

    vm.prank(strategyOwner);
    proxiedStrategy.setWhitelistedCDO(address(cdoEpoch));

    stdstore.target(address(proxiedStrategy)).sig(proxiedStrategy.defaultRecoveryInitialized.selector).checked_write(false);
    stdstore.target(address(proxiedStrategy)).sig(proxiedStrategy.canTransfer.selector).checked_write(true);
    stdstore.target(address(proxiedStrategy)).sig(proxiedStrategy.pendingWithdraws.selector).checked_write(uint256(1));

    proxyAdmin.upgrade(proxy, address(newImplementation));
    assertEq(proxyAdmin.getProxyImplementation(proxy), address(newImplementation), 'implementation was not upgraded');

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(address(cdoEpoch));
    proxiedStrategy.requestWithdraw(0, address(this), 0);

    stdstore.target(address(proxiedStrategy)).sig(proxiedStrategy.pendingWithdraws.selector).checked_write(uint256(0));
    stdstore.target(address(proxiedStrategy)).sig(proxiedStrategy.pendingInstantWithdraws.selector).checked_write(uint256(1));
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(address(cdoEpoch));
    proxiedStrategy.requestWithdraw(0, address(this), 0);

    stdstore.target(address(proxiedStrategy)).sig(proxiedStrategy.pendingInstantWithdraws.selector).checked_write(uint256(0));
    vm.prank(address(cdoEpoch));
    proxiedStrategy.requestWithdraw(0, address(this), 0);
    assertTrue(proxiedStrategy.defaultRecoveryInitialized(), 'first clean request should initialize recovery');
    assertFalse(proxiedStrategy.canTransfer(), 'lazy initialization should clear the legacy transfer flag');
  }

  /// @notice Legacy normal pending receipts can be fully funded after a plain implementation upgrade.
  function testUpgradeWithLegacyPendingWithdrawNeedsNoUpgradeAndCall() external {
    IdleCreditVault creditVault = IdleCreditVault(address(strategy));
    address legacyUser = makeAddr('legacyPendingUpgradeUser');
    _depositWithUser(legacyUser, 10_000 * ONE_SCALE, true);

    vm.prank(legacyUser);
    uint256 claimBasis = cdoEpoch.requestWithdraw(0, address(AAtranche));
    assertEq(creditVault.pendingWithdraws(), claimBasis, 'legacy pending basis was not recorded');

    // Simulate a legacy receipt, which predates the appended per-epoch recovery mapping.
    stdstore
      .target(address(creditVault))
      .sig(creditVault.withdrawsRequestsByEpoch.selector)
      .with_key(legacyUser)
      .with_key(creditVault.epochNumber())
      .checked_write(uint256(0));
    // Simulate the appended storage values immediately after a plain proxy implementation upgrade.
    stdstore.target(address(creditVault)).sig(creditVault.defaultRecoveryInitialized.selector).checked_write(false);
    stdstore.target(address(creditVault)).sig(creditVault.canTransfer.selector).checked_write(true);

    _startEpochAndCheckPrices(0);
    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch());
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);

    assertEq(creditVault.pendingWithdraws(), 0, 'successful stop did not fund legacy pending receipts');
    assertFalse(creditVault.defaultRecoveryInitialized(), 'stop should not require migration initialization');

    idleCDO.depositAA(1_000 * ONE_SCALE);
    vm.roll(block.number + 1);
    cdoEpoch.requestWithdraw(0, address(AAtranche));
    assertTrue(creditVault.defaultRecoveryInitialized(), 'next new request should initialize recovery lazily');
    assertFalse(creditVault.canTransfer(), 'lazy initialization should clear the legacy transfer flag');

    uint256 legacyBalancePre = underlying.balanceOf(legacyUser);
    vm.prank(legacyUser);
    cdoEpoch.claimWithdrawRequest();
    assertEq(underlying.balanceOf(legacyUser) - legacyBalancePre, claimBasis, 'legacy funded claim is wrong');
  }

  function testLazyInitializeClearsOnlyStaleClosedCounters() external {
    IdleCreditVault creditVault = IdleCreditVault(address(strategy));
    address user1 = makeAddr('closedMigrationUser');
    idleCDO.depositAA(10_000 * ONE_SCALE);
    _depositWithUser(user1, 10_000 * ONE_SCALE, true);
    _startEpochAndCheckPrices(0);

    uint256 grossPrincipal = strategyToken.balanceOf(address(cdoEpoch));
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    deal(defaultUnderlying, borrower, grossPrincipal + expectedInterest);
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 1);

    vm.prank(user1);
    cdoEpoch.requestWithdraw(0, address(AAtranche));

    uint256 stalePending = 7 * ONE_SCALE;
    stdstore.target(address(creditVault)).sig(creditVault.defaultRecoveryInitialized.selector).checked_write(false);
    stdstore.target(address(creditVault)).sig(creditVault.canTransfer.selector).checked_write(true);
    stdstore.target(address(creditVault)).sig(creditVault.pendingWithdraws.selector).checked_write(stalePending);
    stdstore.target(address(creditVault)).sig(creditVault.apr0TotalPrincipal.selector).checked_write(stalePending);

    cdoEpoch.requestWithdraw(0, address(AAtranche));

    assertTrue(creditVault.defaultRecoveryInitialized(), 'closed vault should initialize recovery lazily');
    assertFalse(creditVault.canTransfer(), 'lazy initialization should clear the legacy transfer flag');
    assertEq(creditVault.pendingWithdraws(), 0, 'closed request must not create borrower-facing pending debt');
    assertEq(creditVault.apr0TotalPrincipal(), 0, 'closed request must not create an APR0 bucket');

    uint256 userBalancePre = underlying.balanceOf(user1);
    vm.prank(user1);
    cdoEpoch.claimWithdrawRequest();
    assertGt(underlying.balanceOf(user1), userBalancePre, 'legacy closed receipt should remain payable');

    uint256 balancePre = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    assertGt(underlying.balanceOf(address(this)), balancePre, 'new closed receipt should remain payable');
  }

  function testInitialize() public view override {
    assertEq(idleCDO.token(), address(underlying));
    assertGe(strategy.price(), ONE_SCALE, 'strategy price is wrong');
    assertTrue(IdleCreditVault(address(strategy)).defaultRecoveryInitialized(), 'default recovery not initialized');
    assertEq(idleCDO.tranchePrice(address(AAtranche)), ONE_SCALE, 'AA price is wrong');
    assertEq(idleCDO.tranchePrice(address(BBtranche)), ONE_SCALE, 'BB price is wrong');
    assertEq(initialAAApr, 0, 'AA apr');
    assertEq(initialBBApr, initialApr, 'BB apr');
    assertEq(idleCDO.oneToken(), ONE_SCALE, 'oneToken');
    assertEq(_cdoMaxDecreaseDefault(), 0, 'legacy max decrease slot should be unused');
  }

  function testCannotDepositWhenEpochRunningOrDefault() external {
    uint256 amount = 10000 * ONE_SCALE;
    idleCDO.depositAA(amount);

    _toggleEpoch(true, 0, 0);

    vm.expectRevert(bytes("Pausable: paused"));
    idleCDO.depositAA(amount);

    // give less funds to borrower so default
    _toggleEpoch(false, initialApr, 1000);
    vm.expectRevert(bytes("Pausable: paused"));
    idleCDO.depositAA(amount);
  }

  function testBBDepositsCanBeDisabledAndReenabledByOwner() external {
    vm.prank(owner);
    cdoEpoch.setBBDepositEnabled(false);

    assertFalse(cdoEpoch.isBBDepositEnabled(), 'BB deposits should be disabled');
    vm.expectRevert(abi.encodeWithSelector(NotAuthorized.selector));
    idleCDO.depositBB(ONE_SCALE);

    uint256 mintedAA = idleCDO.depositAA(ONE_SCALE);
    assertGt(mintedAA, 0, 'AA deposits should remain enabled');

    vm.expectRevert(abi.encodeWithSelector(NotAuthorized.selector));
    cdoEpoch.setBBDepositEnabled(true);

    vm.prank(owner);
    cdoEpoch.setBBDepositEnabled(true);

    assertTrue(cdoEpoch.isBBDepositEnabled(), 'BB deposits should be enabled');
    uint256 mintedBB = idleCDO.depositBB(ONE_SCALE);
    assertGt(mintedBB, 0, 'BB deposit should succeed after opt-in');
  }

  function testBBDepositDuringEpochRespectsBBDepositFlag() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);
    idleCDO.depositBB(10_000 * ONE_SCALE);

    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    vm.stopPrank();

    _startEpochAndCheckPrices(0);

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.depositDuringEpoch(ONE_SCALE, address(BBtranche));
  }

  function testCannotRequestRedeemWhenEpochRunningOrDefault() external {
    uint256 amount = 1 * ONE_SCALE;
    idleCDO.depositAA(amount);
    idleCDO.depositBB(amount);
    vm.roll(block.number + 1);

    // start epoch
    _toggleEpoch(true, 0, 0);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.requestWithdraw(0, address(AAtranche));
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.requestWithdraw(0, address(BBtranche));

    // give less funds to borrower so default
    _toggleEpoch(false, initialApr, 1000);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.requestWithdraw(0, address(AAtranche));
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.requestWithdraw(0, address(BBtranche));
  }

  // @notice normal redeem selectors are not part of the credit vault runtime
  function testRedeems() external override {
    uint256 amount = 1 * ONE_SCALE;
    uint256 mintedAA = idleCDO.depositAA(amount);
    uint256 mintedBB = idleCDO.depositBB(amount);
    _transferBurnedTrancheTokens(address(this), true);
    _transferBurnedTrancheTokens(address(this), false);
    vm.roll(block.number + 1);

    // start epoch
    _toggleEpoch(true, 0, 0);

    // stop epoch
    _toggleEpoch(false, 1e18, 1e18);

    // Credit vaults use request/claim flows only, so direct redeem selectors should be absent.
    (bool successAA,) = address(creditVaultBase).call(abi.encodeWithSignature("withdrawAA(uint256)", 0));
    assertFalse(successAA, "withdrawAA selector should not exist");
    assertEq(mintedAA, IERC20(AAtranche).balanceOf(address(this)), "AAtranche balance changed");
    (bool successBB,) = address(creditVaultBase).call(abi.encodeWithSignature("withdrawBB(uint256)", 0));
    assertFalse(successBB, "withdrawBB selector should not exist");
    assertEq(mintedBB, IERC20(BBtranche).balanceOf(address(this)), "BBtranche balance changed");
  }

  function _expectedFundsEndEpoch() internal view returns (uint256 expected) {
    expected = cdoEpoch.expectedEpochInterest() + IdleCreditVault(address(strategy)).pendingWithdraws();
  }

  function _expectedImpliedVirtualPrice(address _tranche, uint256 elapsed, uint256 duration) internal view returns (uint256) {
    return _expectedImpliedVirtualPrice(_tranche, elapsed, duration, block.timestamp - cdoEpoch.latestHarvestBlock());
  }

  function _expectedImpliedVirtualPrice(address _tranche, uint256 elapsed, uint256 duration, uint256 managementFeeElapsed) internal view returns (uint256) {
    uint256 trancheSupply = IERC20(_tranche).totalSupply();
    uint256 expectedGain = cdoEpoch.expectedEpochInterest() - cdoEpoch.pendingWithdrawFees();
    uint256 accruedGain = expectedGain * elapsed / duration;
    uint256 accruedManagementFee = _calcManagementFee(cdoEpoch.getContractValue(), cdoEpoch.managementFee(), managementFeeElapsed);
    accruedManagementFee += cdoEpoch.pendingManagementFees();
    uint256 aaNav = cdoEpoch.lastNAVAA();
    uint256 bbNav = cdoEpoch.lastNAVBB();
    // Use actual saved NAV, since discounted deposits can leave the cached price unchanged.
    accruedGain += cdoEpoch.getContractValue() + cdoEpoch.pendingManagementFees() - (aaNav + bbNav);
    if (accruedGain > accruedManagementFee) {
      accruedGain -= (accruedGain - accruedManagementFee) * cdoEpoch.fee() / FULL_ALLOC;
    }
    uint256 bbGain = aaNav == 0 ? accruedGain : bbNav == 0 ? 0 : accruedGain * (FULL_ALLOC - cdoEpoch.trancheAPRSplitRatio()) / FULL_ALLOC;
    uint256 bbFee = accruedManagementFee * bbNav / (aaNav + bbNav);
    uint256 trancheGain = _tranche == address(AAtranche) ? aaNav + accruedGain - bbGain - (accruedManagementFee - bbFee) : bbNav + bbGain - bbFee;
    return trancheGain * ONE_TRANCHE_TOKEN / trancheSupply;
  }

  function testDeposits() external override {
    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;
    uint256 totAmount = amount * 2 * ONE_SCALE;

    // AARatio 50%
    idleCDO.depositAA(amountWei);
    assertEq(IERC20Detailed(address(AAtranche)).balanceOf(address(1)), 10**3, 'Min liquidity for AA is not burned');
    _transferBurnedTrancheTokens(address(this), true);
    assertEq(IdleCreditVault(address(strategy)).totEpochDeposits(), amountWei, "totEpochDeposits after AA deposit");

    idleCDO.depositBB(amountWei);
    assertEq(IERC20Detailed(address(BBtranche)).balanceOf(address(1)), 10**3, 'Min liquidity for BB is not burned');
    _transferBurnedTrancheTokens(address(this), false);
    assertEq(IdleCreditVault(address(strategy)).totEpochDeposits(), totAmount, "totEpochDeposits after BB deposit");

    assertEq(underlying.balanceOf(address(idleCDO)), 0, "underlying bal is != 0 in CDO after deposit");
    assertEq(
      strategyToken.balanceOf(address(idleCDO)), 
      totAmount, 
      "strategy bal after deposits is wrong"
    );

    uint256 balAA = IERC20(AAtranche).balanceOf(address(this));
    uint256 balBB = IERC20(BBtranche).balanceOf(address(this));

    // Minted amount is 1:1 with underlyings
    assertEq(balAA, amount * ONE_TRANCHE_TOKEN, "AAtranche bal");
    assertEq(balBB, amount * ONE_TRANCHE_TOKEN, "BBtranche bal");

    assertEq(underlying.balanceOf(address(this)), initialBal - totAmount, "underlying bal");

    // check that trancheAPRSplitRatio and aprs are updated 
    assertApproxEqAbs(idleCDO.trancheAPRSplitRatio(), 25000, 1, "split ratio");
    // limit is 50% of the strategy apr if AAratio is <= 50%
    assertEq(idleCDO.getApr(address(AAtranche)), initialApr / 2, "AA apr");
    // apr will be 150% of the strategy apr if AAratio is == 50%
    assertEq(idleCDO.getApr(address(BBtranche)), initialApr * 3 / 2, "BB apr");

    // start epoch
    _toggleEpoch(true, 0, 0);

    assertEq(underlying.balanceOf(address(idleCDO)), 0, "underlying bal is != 0 in CDO");
    assertEq(
      strategyToken.balanceOf(address(idleCDO)), 
      totAmount, 
      "strategy bal"
    );
    uint256 strategyPrice = strategy.price();
    // end epoch with gain, same apr
    _toggleEpoch(false, 1e18, _expectedFundsEndEpoch());

    // strategy token price is fixed to 1 underlying
    assertEq(strategy.price(), strategyPrice, "strategy price changed");

    // virtualPrice should increase too
    assertGt(idleCDO.virtualPrice(address(AAtranche)), ONE_SCALE, "AA virtual price");
    assertGt(idleCDO.virtualPrice(address(BBtranche)), ONE_SCALE, "BB virtual price");
  }

  function testImpliedVirtualPriceAccruesExpectedInterestDuringEpoch() external {
    IdleCreditVaultImpliedPrice impliedPrice = new IdleCreditVaultImpliedPrice();
    uint256 amountWei = 10000 * ONE_SCALE;

    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);

    uint256 aaVirtualPrice = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 bbVirtualPrice = cdoEpoch.virtualPrice(address(BBtranche));
    assertEq(impliedPrice.impliedVirtualPrice(address(AAtranche)), aaVirtualPrice, 'AA implied price before epoch');
    assertEq(impliedPrice.impliedVirtualPrice(address(BBtranche)), bbVirtualPrice, 'BB implied price before epoch');

    _startEpochAndCheckPrices(0);
    assertEq(impliedPrice.impliedVirtualPrice(address(AAtranche)), aaVirtualPrice, 'AA implied price at epoch start');
    assertEq(impliedPrice.impliedVirtualPrice(address(BBtranche)), bbVirtualPrice, 'BB implied price at epoch start');

    uint256 duration = cdoEpoch.epochDuration();
    uint256 elapsed = duration / 2;
    vm.warp(cdoEpoch.epochEndDate() - (duration - elapsed));

    uint256 aaImpliedHalf = impliedPrice.impliedVirtualPrice(address(AAtranche));
    uint256 bbImpliedHalf = impliedPrice.impliedVirtualPrice(address(BBtranche));
    assertEq(aaImpliedHalf, _expectedImpliedVirtualPrice(address(AAtranche), elapsed, duration), 'AA half epoch implied price');
    assertEq(bbImpliedHalf, _expectedImpliedVirtualPrice(address(BBtranche), elapsed, duration), 'BB half epoch implied price');
    assertGt(aaImpliedHalf, cdoEpoch.virtualPrice(address(AAtranche)), 'AA implied price should include interest');
    assertGt(bbImpliedHalf, cdoEpoch.virtualPrice(address(BBtranche)), 'BB implied price should include interest');

    vm.warp(cdoEpoch.epochEndDate());
    uint256 aaImpliedEnd = impliedPrice.impliedVirtualPrice(address(AAtranche));
    uint256 bbImpliedEnd = impliedPrice.impliedVirtualPrice(address(BBtranche));

    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch());
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);

    assertApproxEqAbs(cdoEpoch.virtualPrice(address(AAtranche)), aaImpliedEnd, 1, 'AA implied price should match stopped price');
    assertApproxEqAbs(cdoEpoch.virtualPrice(address(BBtranche)), bbImpliedEnd, 1, 'BB implied price should match stopped price');
  }

  function testImpliedVirtualPriceAccruesExpectedInterestNetOfManagementFeesDuringEpoch() external {
    IdleCreditVaultImpliedPrice impliedPrice = new IdleCreditVaultImpliedPrice();
    uint256 amountWei = 10000 * ONE_SCALE;
    uint256 managementFee = 1_000; // 1%

    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, managementFee);

    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);

    _startEpochAndCheckPrices(0);

    uint256 duration = cdoEpoch.epochDuration();
    uint256 elapsed = duration / 2;
    vm.warp(cdoEpoch.epochEndDate() - (duration - elapsed));

    assertEq(
      impliedPrice.impliedVirtualPrice(address(AAtranche)),
      _expectedImpliedVirtualPrice(address(AAtranche), elapsed, duration),
      'AA half epoch implied price should include management fee'
    );
    assertEq(
      impliedPrice.impliedVirtualPrice(address(BBtranche)),
      _expectedImpliedVirtualPrice(address(BBtranche), elapsed, duration),
      'BB half epoch implied price should include management fee'
    );
  }

  function testImpliedVirtualPriceUsesUncheckpointedManagementFeeElapsed() external {
    IdleCreditVaultImpliedPrice impliedPrice = new IdleCreditVaultImpliedPrice();
    uint256 managementFee = 1_000; // 1%

    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(10e18, 10e18);
    vm.stopPrank();

    idleCDO.depositAA(1000 * ONE_SCALE);
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    vm.stopPrank();

    _startEpochAndCheckPrices(0);
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, managementFee);

    uint256 duration = cdoEpoch.epochDuration();
    uint256 firstElapsed = duration / 2;
    vm.warp(cdoEpoch.epochEndDate() - (duration - firstElapsed));

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);

    address user = makeAddr('impliedMidEpochMgmtFee');
    uint256 depositAmount = 1000 * ONE_SCALE;
    deal(defaultUnderlying, user, depositAmount);

    vm.startPrank(user);
    IERC20Detailed(defaultUnderlying).approve(address(cdoEpoch), depositAmount);
    cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));
    vm.stopPrank();

    uint256 secondElapsed = duration / 4;
    vm.warp(block.timestamp + secondElapsed);

    assertEq(
      impliedPrice.impliedVirtualPrice(address(AAtranche)),
      _expectedImpliedVirtualPrice(address(AAtranche), firstElapsed + secondElapsed, duration, secondElapsed),
      'AA implied price should only subtract uncheckpointed management fee'
    );
  }

  /// @notice test init values for both cdo and strategy
  function testInitValues() external view {
    IdleCreditVault _strategy = IdleCreditVault(address(strategy));

    // IdleCDOEpoch vars
    assertEq(_cdoUnlentPerc(), 0, "unlentPerc");
    // this is overidden in the test
    // assertEq(_cdoLossToleranceBps(), FULL_ALLOC, 'lossTokenranceBps is wrong');
    assertEq(cdoEpoch.trancheAPRSplitRatio(), FULL_ALLOC, 'trancheAPRSplitRatio is wrong');
    assertEq(cdoEpoch.epochDuration(), 36.5 days, 'epochDuration is wrong');
    assertEq(cdoEpoch.bufferPeriod(), 5 days, 'bufferPeriod is wrong');
    assertEq(cdoEpoch.instantWithdrawDelay(), 3 days, 'instantWithdrawDelay is wrong');
    assertEq(cdoEpoch.allowAAWithdrawRequest(), true, 'allowAAWithdrawRequest is wrong');
    assertEq(cdoEpoch.allowBBWithdrawRequest(), true, 'allowBBWithdrawRequest is wrong');
    assertEq(cdoEpoch.instantWithdrawAprDelta(), 1.5e18, 'instantWithdrawAprDelta is wrong');
    // assertEq(_cdoDirectDeposit(), true, 'directDeposit is wrong');
    // assertEq(cdoEpoch.keyring() != address(0), true, 'keyring address is wrong');
    // assertEq(cdoEpoch.keyringPolicyId() != 0, true, 'keyring policy id is wrong');

    // IdleCreditVault vars
    assertEq(_strategy.epochNumber(), 0, 'epochNumber is wrong');
    assertEq(_strategy.manager(), manager, 'manager is wrong');
    assertEq(_strategy.borrower(), borrower, 'borrower is wrong');
    assertEq(_strategy.lastApr(), _scaleAprWithBuffer(initialProvidedApr), 'lastApr is wrong');
    assertEq(_strategy.maxApr(), _strategy.DEFAULT_MAX_APR(), 'maxApr is wrong');
    assertEq(IERC20Detailed(address(_strategy)).name(), "Pareto Credit Vault testBorrower", 'token name is wrong');
    assertEq(IERC20Detailed(address(_strategy)).symbol(), "testBorrower", 'symbol is wrong');
    assertEq(IERC20Detailed(address(_strategy)).decimals(), IERC20Detailed(defaultUnderlying).decimals(), 'decimals is wrong');
    assertEq(_strategy.owner(), owner, 'owner is wrong');
  }

  function testSetBorrower() external {
    IdleCreditVault _strategy = IdleCreditVault(address(strategy));
    address newBorrower = makeAddr('newBorrower');

    vm.expectRevert(bytes("Ownable: caller is not the owner"));
    _strategy.setBorrower(newBorrower);

    vm.prank(owner);
    _strategy.setBorrower(newBorrower);
    assertEq(_strategy.borrower(), newBorrower, 'borrower is wrong');

    vm.startPrank(owner);
    vm.expectRevert(bytes("IS_0"));
    _strategy.setBorrower(address(0));
    vm.stopPrank();
  }

  function testSetIsInterestMintedOnlyOwner() external {
    vm.expectRevert(abi.encodeWithSelector(NotAuthorized.selector));
    vm.prank(manager);
    cdoEpoch.setIsInterestMinted(true);

    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);
    assertEq(cdoEpoch.isInterestMinted(), true, 'isInterestMinted is wrong');
  }

  function testSetIsProgrammableBorrowerOnlyOwner() external {
    vm.expectRevert(abi.encodeWithSelector(NotAuthorized.selector));
    vm.prank(manager);
    cdoEpoch.setIsProgrammableBorrower(true);

    vm.prank(owner);
    cdoEpoch.setIsProgrammableBorrower(true);
    assertEq(cdoEpoch.isProgrammableBorrower(), true, 'isProgrammableBorrower is wrong');
  }

  function testSetIsProgrammableBorrowerRevertsDuringEpoch() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);
    _transferBurnedTrancheTokens(address(this), true);
    _startEpochAndCheckPrices(0);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(owner);
    cdoEpoch.setIsProgrammableBorrower(true);
  }

  function testStartEpochRevertsInProgrammableModeWithPendingInstantWithdraws() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);
    _startEpochAndCheckPrices(0);
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);
    _stopEpochAndCheckPrices(0, initialProvidedApr / 2, _expectedFundsEndEpoch());

    cdoEpoch.requestWithdraw(0, address(AAtranche));
    assertGt(IdleCreditVault(address(strategy)).pendingInstantWithdraws(), 0, 'instant withdraw should be pending');

    vm.prank(owner);
    cdoEpoch.setIsProgrammableBorrower(true);

    vm.warp(cdoEpoch.epochEndDate() + cdoEpoch.bufferPeriod() + 1);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.startEpoch();
    assertEq(cdoEpoch.isEpochRunning(), false, 'failed start should not strand a live epoch');

    vm.prank(owner);
    cdoEpoch.setIsProgrammableBorrower(false);
  }

  function testContractBorrowerWithCodeDoesNotRequireProgrammableMode() external {
    IdleCreditVault _strategy = IdleCreditVault(address(strategy));
    NonProgrammableBorrower safeLikeBorrower = new NonProgrammableBorrower();
    uint256 amount = 10_000 * ONE_SCALE;

    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    vm.prank(owner);
    _strategy.setBorrower(address(safeLikeBorrower));

    vm.prank(manager);
    cdoEpoch.startEpoch();

    assertEq(cdoEpoch.isEpochRunning(), true, 'epoch should start');
    assertEq(cdoEpoch.isProgrammableBorrower(), false, 'contract borrower should not be auto-programmable');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(address(safeLikeBorrower)), amount, 'contract borrower did not receive funds');
  }

  function testSetBorrowerAffectsEpochFlows() external {
    IdleCreditVault _strategy = IdleCreditVault(address(strategy));
    address newBorrower = makeAddr('newBorrower');
    uint256 amount = 10000 * ONE_SCALE;

    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    vm.prank(owner);
    _strategy.setBorrower(newBorrower);

    vm.prank(newBorrower);
    IERC20Detailed(defaultUnderlying).approve(address(cdoEpoch), type(uint256).max);

    uint256 oldBorrowerBal = IERC20Detailed(defaultUnderlying).balanceOf(borrower);
    uint256 newBorrowerBal = IERC20Detailed(defaultUnderlying).balanceOf(newBorrower);

    _toggleEpoch(true, 0, 0);

    // epoch start sends deposits to the borrower currently configured in the strategy
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(newBorrower) - newBorrowerBal, amount, 'new borrower did not receive funds');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(borrower), oldBorrowerBal, 'old borrower received funds');

    uint256 expected = _expectedFundsEndEpoch();
    deal(defaultUnderlying, newBorrower, expected + 1);
    uint256 newBorrowerBalPreStop = IERC20Detailed(defaultUnderlying).balanceOf(newBorrower);
    uint256 oldBorrowerBalPreStop = IERC20Detailed(defaultUnderlying).balanceOf(borrower);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialApr, 0);
    assertEq(cdoEpoch.defaulted(), false, 'vault defaulted');
    assertEq(newBorrowerBalPreStop - IERC20Detailed(defaultUnderlying).balanceOf(newBorrower), expected, 'funds not taken from new borrower');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(borrower), oldBorrowerBalPreStop, 'old borrower paid funds');
  }

  /// @notice test only owner or manager methods
  function testOnlyOwnerOrManagerVariables() external {
    // setEpochParams
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.setEpochParams(1, 5 days);

    vm.prank(owner);
    cdoEpoch.setEpochParams(1, 4 days);
    assertEq(cdoEpoch.epochDuration(), 1, 'epochDuration is wrong');
    assertEq(cdoEpoch.bufferPeriod(), 4 days, 'bufferPeriod is wrong');

    vm.prank(manager);
    cdoEpoch.setEpochParams(2, 3 days);
    assertEq(cdoEpoch.epochDuration(), 2, 'epochDuration is wrong');
    assertEq(cdoEpoch.bufferPeriod(), 3 days, 'bufferPeriod is wrong');

    // epochDuration cannot be 0
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.setEpochParams(0, 1 days);

    // setInstantWithdrawParams
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.setInstantWithdrawParams(1, 1, true);

    vm.prank(owner);
    cdoEpoch.setInstantWithdrawParams(1, 1, true);
    assertEq(cdoEpoch.instantWithdrawDelay(), 1, 'instantWithdrawDelay is wrong');
    assertEq(cdoEpoch.instantWithdrawAprDelta(), 1, 'instantWithdrawAprDelta is wrong');
    assertEq(cdoEpoch.disableInstantWithdraw(), true, 'disableInstantWithdraw is wrong');

    vm.prank(owner);
    cdoEpoch.setInstantWithdrawParams(2, 2, false);
    assertEq(cdoEpoch.instantWithdrawDelay(), 2, 'instantWithdrawDelay update 2 is wrong');
    assertEq(cdoEpoch.instantWithdrawAprDelta(), 2, 'instantWithdrawAprDelta update 2 is wrong');
    assertEq(cdoEpoch.disableInstantWithdraw(), false, 'disableInstantWithdraw update 2 is wrong');

    _toggleEpoch(true, 0, 0);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.setEpochParams(4, 3 days);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.setInstantWithdrawParams(4, 3 days, false);

    vm.startPrank(manager);
    IdleCDOEpochVariant _vault = IdleCDOEpochVariant(address(idleCDO));
    vm.warp(_vault.epochEndDate() + 1);
    // stopEpoch and close pool by passing 1 as second param
    _vault.stopEpoch(0, 1);
    // epoch params cannot be updated anymore
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.setEpochParams(1, 1 days);
    vm.stopPrank();
  }

  function testMaxWithdrawable() external {
    assertEq(cdoEpoch.maxWithdrawable(address(this), idleCDO.AATranche()), 0, 'maxWithdrawable AA is wrong');
    assertEq(cdoEpoch.maxWithdrawable(address(this), idleCDO.BBTranche()), 0, 'maxWithdrawable BB is wrong');

    // make a deposit
    uint256 amount = 10000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    (uint256 interest,) = _calcInterestForTranche(address(AAtranche), 10000 * ONE_TRANCHE_TOKEN);
    assertEq(cdoEpoch.maxWithdrawable(address(this), idleCDO.AATranche()), amount + interest, 'maxWithdrawable is wrong');

    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    assertEq(cdoEpoch.maxWithdrawable(address(this), idleCDO.AATranche()), amount + interest - (interest / 10), 'maxWithdrawable with fees is wrong');

    _setManagementFee(1_000); // 1%
    uint256 managementFee = _calcManagementFee(amount, 1_000, cdoEpoch.epochDuration());
    uint256 performanceFee = (interest - managementFee) / 10;
    assertEq(
      cdoEpoch.maxWithdrawable(address(this), idleCDO.AATranche()),
      amount + interest - performanceFee - managementFee,
      'maxWithdrawable with management fee is wrong'
    );
  }

  function testMaxWithdrawableIncludesElapsedManagementFee() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 mgmtFeeRate = 1_000; // 1%

    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    _setManagementFee(mgmtFeeRate);

    uint256 trancheAmount = idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    vm.warp(block.timestamp + 365 days);

    uint256 previewed = cdoEpoch.maxWithdrawable(address(this), address(AAtranche));
    uint256 requested = cdoEpoch.requestWithdraw(trancheAmount, address(AAtranche));

    assertEq(previewed, requested, "maxWithdrawable should include elapsed management fee");
  }

  /// @notice Fee-inclusive views match accounting in both the buffer and a running epoch.
  /// @param withBB Whether both tranches have capital.
  /// @param running Whether the epoch is running when prices are read.
  function testVirtualPriceIncludesElapsedManagementFees(bool withBB, bool running) external {
    idleCDO.depositAA(1_000 * ONE_SCALE);
    if (withBB) idleCDO.depositBB(100 * ONE_SCALE);
    _setManagementFee(1_000);
    if (running) _toggleEpoch(true, 0, 0);
    uint256 checkpoint = cdoEpoch.latestHarvestBlock();
    uint256 bookedFees = cdoEpoch.unclaimedFees();
    vm.warp(block.timestamp + 7 days);
    uint256 accrued = _calcManagementFee(cdoEpoch.getContractValue(), 1_000, block.timestamp - checkpoint);
    uint256 juniorFee = accrued * cdoEpoch.lastNAVBB() / (cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB());
    uint256 aaPrice = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 bbPrice = cdoEpoch.virtualPrice(address(BBtranche));
    assertEq(aaPrice, (cdoEpoch.lastNAVAA() - accrued + juniorFee) * ONE_TRANCHE / AAtranche.totalSupply());
    if (withBB) assertEq(bbPrice, (cdoEpoch.lastNAVBB() - juniorFee) * ONE_TRANCHE / BBtranche.totalSupply());
    assertLt(aaPrice, cdoEpoch.priceAA(), 'elapsed fee missing');
    assertEq(cdoEpoch.unclaimedFees(), bookedFees, 'view booked fees');
    assertEq(cdoEpoch.pendingManagementFees(), 0, 'view allocated fees');
    assertEq(cdoEpoch.latestHarvestBlock(), checkpoint, 'view checkpointed fees');
    vm.prank(owner);
    cdoEpoch.updateAccounting();
    assertEq(cdoEpoch.priceAA(), aaPrice, 'AA preview differs from accounting');
    assertEq(cdoEpoch.priceBB(), bbPrice, 'BB preview differs from accounting');
    assertEq(cdoEpoch.virtualPrice(address(AAtranche)), aaPrice, 'AA fee counted twice');
    assertEq(cdoEpoch.virtualPrice(address(BBtranche)), bbPrice, 'BB fee counted twice');
  }

  /// @notice Quotes and dependent views match accounting across fees, gains, losses and junior wipes.
  /// @param aa Initial senior principal, bounded to funded test balances.
  /// @param bb Initial junior principal, including an empty tranche.
  /// @param rate Annual management fee, bounded to the protocol maximum.
  /// @param elapsed Time split between a fee checkpoint and the price preview.
  /// @param value Remaining managed value as a fraction of NAV, including gains and a full loss.
  function testFuzzVirtualPriceMatchesAccounting(uint256 aa, uint256 bb, uint256 rate, uint256 elapsed, uint256 value) external {
    aa = bound(aa, ONE_SCALE, 1_000_000 * ONE_SCALE);
    bb = bound(bb, 0, 1_000_000 * ONE_SCALE);
    rate = bound(rate, 0, 2_000);
    elapsed = bound(elapsed, 0, 365 days);
    value = bound(value, 0, 2 * FULL_ALLOC);
    deal(defaultUnderlying, address(this), aa + bb, true);
    idleCDO.depositAA(aa);
    if (bb != 0) idleCDO.depositBB(bb);
    _setFeeParams(TL_MULTISIG, value % 20_001, FULL_ALLOC, rate);
    vm.warp(block.timestamp + elapsed / 2);
    _setManagementFee(rate);
    // Change backing independently of booked fees to exercise investment PnL and fee allocation together.
    deal(address(strategy), address(cdoEpoch), cdoEpoch.unclaimedFees() + cdoEpoch.getContractValue() * value / FULL_ALLOC, true);
    vm.warp(block.timestamp + elapsed - elapsed / 2);
    uint256 aaPrice = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 bbPrice = cdoEpoch.virtualPrice(address(BBtranche));
    uint256 aaRatio = cdoEpoch.getCurrentAARatio();
    uint256 aaApr = cdoEpoch.getApr(address(AAtranche));
    uint256 bbApr = cdoEpoch.getApr(address(BBtranche));
    vm.prank(owner);
    cdoEpoch.updateAccounting();
    assertEq(cdoEpoch.priceAA(), aaPrice, 'AA quote differs from accounting');
    assertEq(cdoEpoch.priceBB(), bbPrice, 'BB quote differs from accounting');
    assertEq(cdoEpoch.getCurrentAARatio(), aaRatio, 'ratio quote differs from accounting');
    assertEq(cdoEpoch.getApr(address(AAtranche)), aaApr, 'AA APR quote differs from accounting');
    assertEq(cdoEpoch.getApr(address(BBtranche)), bbApr, 'BB APR quote differs from accounting');
    assertEq(cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB(), cdoEpoch.getContractValue(), 'fees or PnL were allocated twice');
  }

  /// @notice Elapsed fees recompute NAV per share after discounted deposits leave the saved price behind.
  function testVirtualPriceElapsedFeesAfterMidEpochDeposit() external {
    idleCDO.depositAA(1_000 * ONE_SCALE);
    _setManagementFee(1_000);
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    vm.stopPrank();
    _toggleEpoch(true, 0, 0);
    vm.warp(block.timestamp + cdoEpoch.epochDuration() / 2);
    cdoEpoch.depositDuringEpoch(1_000 * ONE_SCALE, address(AAtranche));
    uint256 savedPrice = cdoEpoch.priceAA();
    assertEq(cdoEpoch.virtualPrice(address(AAtranche)), savedPrice, 'zero elapsed fee should preserve saved price');
    vm.warp(block.timestamp + 1 minutes);
    uint256 quotedPrice = cdoEpoch.virtualPrice(address(AAtranche));
    assertGt(quotedPrice, savedPrice, 'NAV per share should include the discounted mint');
    vm.prank(owner);
    cdoEpoch.updateAccounting();
    assertEq(cdoEpoch.priceAA(), quotedPrice, 'quote differs from accounting after discounted mint');
  }

  /// @notice A fee-rate checkpoint and a later elapsed period are allocated together without double charging.
  function testVirtualPriceIncludesPendingAndElapsedManagementFees() external {
    idleCDO.depositAA(900 * ONE_SCALE);
    idleCDO.depositBB(100 * ONE_SCALE);
    _setManagementFee(1_000);
    vm.warp(block.timestamp + 365 days);
    _setManagementFee(2_000);
    assertEq(cdoEpoch.pendingManagementFees(), 10 * ONE_SCALE);
    vm.warp(block.timestamp + 365 days);
    uint256 aaPrice = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 bbPrice = cdoEpoch.virtualPrice(address(BBtranche));
    assertEq(aaPrice, 970_200, 'AA must include both fee periods');
    assertEq(bbPrice, 970_200, 'BB fees must follow NAV, not yield allocation');
    assertEq(cdoEpoch.pendingManagementFees(), 10 * ONE_SCALE, 'view changed booked fees');
    vm.prank(owner);
    cdoEpoch.updateAccounting();
    assertEq(cdoEpoch.priceAA(), aaPrice);
    assertEq(cdoEpoch.priceBB(), bbPrice);
    assertEq(cdoEpoch.unclaimedFees(), 29_800_000, 'wrong total management fee');
  }

  /// @notice Zero fees and the first-epoch waiver leave both initialized and empty tranche prices unchanged.
  /// @param firstEpoch Whether the nonzero fee is waived before the first successful epoch stop.
  function testVirtualPriceManagementFeeWaiver(bool firstEpoch) external {
    idleCDO.depositAA(1_000 * ONE_SCALE);
    if (!firstEpoch) stdstore.target(address(strategy)).sig(IdleCreditVault(address(strategy)).epochNumber.selector).checked_write(1);
    vm.prank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, firstEpoch ? 1_000 : 0);
    vm.warp(block.timestamp + 365 days);
    assertEq(cdoEpoch.virtualPrice(address(AAtranche)), ONE_SCALE);
    assertEq(cdoEpoch.virtualPrice(address(BBtranche)), ONE_SCALE);
    assertEq(cdoEpoch.unclaimedFees(), 0);
  }

  /// @notice Total elapsed fees may exceed a tiny BB NAV while its proportional fee still rounds to zero.
  function testVirtualPriceElapsedFeesPreserveTinyBB() external {
    idleCDO.depositAA(1_000 * ONE_SCALE);
    idleCDO.depositBB(1);
    _setManagementFee(1_000);
    vm.warp(block.timestamp + 1 days);
    assertGt(_calcManagementFee(cdoEpoch.getContractValue(), 1_000, 1 days), cdoEpoch.lastNAVBB());
    assertEq(cdoEpoch.virtualPrice(address(BBtranche)), ONE_SCALE);
    vm.prank(owner);
    cdoEpoch.updateAccounting();
    assertEq(cdoEpoch.lastNAVBB(), 1);
    assertEq(cdoEpoch.priceBB(), ONE_SCALE);
  }

  function testManagementFeeAccruesOnLiveNav() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 mgmtFee = 1_000; // 1%

    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    _setManagementFee(mgmtFee);

    vm.warp(block.timestamp + 365 days);

    uint256 expectedFee = _calcManagementFee(amount, mgmtFee, 365 days);
    vm.prank(owner);
    cdoEpoch.updateAccounting();

    assertEq(cdoEpoch.unclaimedFees(), expectedFee, "management fee not checkpointed");
    assertEq(cdoEpoch.getContractValue(), amount - expectedFee, "checkpointed management fee changed NAV");
  }

  function testSetManagementFeeCheckpointsBeforeRateChange() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 firstFeeRate = 1_000; // 1%
    uint256 secondFeeRate = 2_000; // 2%

    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    _setManagementFee(firstFeeRate);

    vm.warp(block.timestamp + 365 days);
    _setManagementFee(secondFeeRate);

    uint256 firstYearFee = _calcManagementFee(amount, firstFeeRate, 365 days);
    assertEq(cdoEpoch.unclaimedFees(), firstYearFee, "first management fee period not checkpointed");
    assertEq(cdoEpoch.getContractValue(), amount - firstYearFee, "NAV wrong after fee-rate change");

    vm.warp(block.timestamp + 365 days);
    vm.prank(owner);
    cdoEpoch.updateAccounting();
    uint256 secondYearFee = _calcManagementFee(amount - firstYearFee, secondFeeRate, 365 days);
    assertEq(cdoEpoch.unclaimedFees(), firstYearFee + secondYearFee, 'new management fee applied retroactively');
    assertEq(cdoEpoch.getContractValue(), amount - firstYearFee - secondYearFee, 'NAV wrong after second checkpoint');
  }

  function testStopEpochPaysManagementFee() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 mgmtFee = 1_000; // 1%

    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    _setManagementFee(mgmtFee);

    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(initialProvidedApr, initialProvidedApr);
    cdoEpoch.startEpoch();
    vm.stopPrank();

    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    uint256 feeReceiverBalPre = IERC20Detailed(defaultUnderlying).balanceOf(TL_MULTISIG);

    deal(defaultUnderlying, borrower, expectedInterest);
    vm.warp(cdoEpoch.epochEndDate());

    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);

    uint256 expectedMgmtFee = _calcManagementFee(amount, mgmtFee, 365 days);
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(TL_MULTISIG) - feeReceiverBalPre, expectedMgmtFee, 'fee receiver got wrong management fee');
    assertEq(cdoEpoch.unclaimedFees(), 0, 'unclaimed fees should be cleared after stop');
    assertEq(cdoEpoch.lastEpochInterest(), expectedInterest - expectedMgmtFee, 'net epoch interest should include management fee');
    assertEq(cdoEpoch.getContractValue(), amount + expectedInterest - expectedMgmtFee, 'vault NAV after stop does not include management fee');
  }

  function testStopEpochCarriesManagementFeesAboveGrossInterest() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 managementFeeRate = 2_000; // 2%
    uint256 lowGrossInterest = 100 * ONE_SCALE;

    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    _setManagementFee(managementFeeRate);

    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(initialProvidedApr, initialProvidedApr);
    cdoEpoch.startEpoch();
    vm.stopPrank();

    uint256 feeReceiverBalanceBefore = IERC20Detailed(defaultUnderlying).balanceOf(TL_MULTISIG);

    deal(defaultUnderlying, borrower, lowGrossInterest);
    vm.warp(cdoEpoch.epochEndDate());

    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, lowGrossInterest);

    uint256 accruedManagementFee = _calcManagementFee(amount, managementFeeRate, 365 days);
    uint256 carriedFee = accruedManagementFee - lowGrossInterest;

    assertGt(accruedManagementFee, lowGrossInterest, 'test setup should exceed gross interest');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(TL_MULTISIG) - feeReceiverBalanceBefore, lowGrossInterest, 'only fundable fees should be paid');
    assertEq(cdoEpoch.unclaimedFees(), carriedFee, 'unfunded management fees should remain accrued');
    assertEq(cdoEpoch.lastEpochInterest(), 0, 'net epoch interest should be zero');
    assertEq(cdoEpoch.getContractValue(), amount + lowGrossInterest - accruedManagementFee, 'NAV should include unpaid fees');
  }

  function testClosePoolRecallsGrossPrincipalBackingCarriedFees() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 managementFeeRate = 2_000;
    uint256 lowGrossInterest = 100 * ONE_SCALE;

    idleCDO.depositAA(amount);
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, managementFeeRate);

    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(initialProvidedApr, initialProvidedApr);
    cdoEpoch.startEpoch();
    vm.stopPrank();

    deal(defaultUnderlying, borrower, lowGrossInterest);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, lowGrossInterest);

    uint256 carriedFee = cdoEpoch.unclaimedFees();
    assertGt(carriedFee, 0, 'test requires a carried fee');
    _setManagementFee(0);

    vm.startPrank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);
    cdoEpoch.startEpoch();
    vm.stopPrank();
    uint256 grossPrincipal = strategyToken.balanceOf(address(cdoEpoch));
    assertEq(grossPrincipal, cdoEpoch.getContractValue() + carriedFee, 'gross principal should include fee backing');
    assertEq(cdoEpoch.expectedEpochInterest(), 0, 'second epoch should have zero interest');

    deal(defaultUnderlying, borrower, grossPrincipal);
    uint256 borrowerBalancePre = underlying.balanceOf(borrower);
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 1);

    assertEq(borrowerBalancePre - underlying.balanceOf(borrower), grossPrincipal, 'close did not recall gross principal');
    assertEq(cdoEpoch.unclaimedFees(), carriedFee, 'unfunded fee debt should remain backed');
    assertFalse(cdoEpoch.defaulted(), 'grossly funded close should not default');
  }

  function testStopEpochSplitsManagementFeeBetweenFeeReceiverAndOwner() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 mgmtFee = 1_000; // 1%
    uint256 feeSplit = 80_000; // 80% to feeReceiver, 20% to owner
    address creatorFeeReceiver = makeAddr("creatorFeeReceiver");

    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    _setFeeParams(creatorFeeReceiver, 0, feeSplit, mgmtFee);

    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(initialProvidedApr, initialProvidedApr);
    cdoEpoch.startEpoch();
    vm.stopPrank();

    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    uint256 receiverBalPre = IERC20Detailed(defaultUnderlying).balanceOf(creatorFeeReceiver);
    uint256 ownerBalPre = IERC20Detailed(defaultUnderlying).balanceOf(owner);

    deal(defaultUnderlying, borrower, expectedInterest);
    vm.warp(cdoEpoch.epochEndDate());

    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);

    uint256 expectedMgmtFee = _calcManagementFee(amount, mgmtFee, 365 days);
    uint256 expectedReceiverFee = expectedMgmtFee * feeSplit / FULL_ALLOC;
    uint256 expectedOwnerFee = expectedMgmtFee - expectedReceiverFee;
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(creatorFeeReceiver) - receiverBalPre, expectedReceiverFee, 'fee receiver got wrong split');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(owner) - ownerBalPre, expectedOwnerFee, 'owner got wrong split');
  }

  function testSetFeeParamsRevertsWhenFeeReceiverIsZero() external {
    address currentFeeReceiver = cdoEpoch.feeReceiver();
    uint256 currentFee = cdoEpoch.fee();
    uint256 currentFeeSplit = cdoEpoch.feeSplit();
    uint256 currentManagementFee = cdoEpoch.managementFee();

    vm.prank(owner);
    vm.expectRevert(Is0.selector);
    cdoEpoch.setFeeParams(address(0), 1, 80_000, 1);

    assertEq(cdoEpoch.feeReceiver(), currentFeeReceiver, "fee receiver changed");
    assertEq(cdoEpoch.fee(), currentFee, "fee changed");
    assertEq(cdoEpoch.feeSplit(), currentFeeSplit, "fee split changed");
    assertEq(cdoEpoch.managementFee(), currentManagementFee, "management fee changed");
  }

  function testStopEpochSendsAllFeesToOwnerWhenFeeSplitIsZero() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 mgmtFee = 1_000; // 1%

    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    _setFeeParams(TL_MULTISIG, 0, 0, mgmtFee);

    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(initialProvidedApr, initialProvidedApr);
    cdoEpoch.startEpoch();
    vm.stopPrank();

    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    uint256 ownerBalPre = IERC20Detailed(defaultUnderlying).balanceOf(owner);
    uint256 feeReceiverBalPre = IERC20Detailed(defaultUnderlying).balanceOf(TL_MULTISIG);

    deal(defaultUnderlying, borrower, expectedInterest);
    vm.warp(cdoEpoch.epochEndDate());

    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);

    assertEq(cdoEpoch.feeReceiver(), TL_MULTISIG, 'fee receiver should stay set');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(TL_MULTISIG), feeReceiverBalPre, 'fee receiver should get no fees');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(owner) - ownerBalPre, _calcManagementFee(amount, mgmtFee, 365 days), 'owner should receive all fees');
  }

  function testRequestWithdrawChargesManagementFeeUpfront() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 mgmtFeeRate = 1_000; // 1%

    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    _setManagementFee(mgmtFeeRate);

    uint256 trancheAmount = idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    uint256 principal = _navForShares(address(AAtranche), trancheAmount);
    (uint256 netInterest, ) = _calcInterestForTranche(address(AAtranche), trancheAmount);
    uint256 claimAmountPreFee = principal + netInterest;
    uint256 expectedMgmtFee = _calcManagementFee(principal, mgmtFeeRate, _withdrawRequestManagementFeeDuration());
    uint256 expectedClaimAmount = claimAmountPreFee - expectedMgmtFee;

    uint256 requested = cdoEpoch.requestWithdraw(trancheAmount, address(AAtranche));

    assertEq(requested, expectedClaimAmount, "withdraw receipt should be haircut by management fee");
    assertEq(cdoEpoch.pendingWithdrawFees(), expectedMgmtFee, "pending withdraw fees should include management fee");
    assertEq(IdleCreditVault(address(strategy)).pendingWithdraws(), expectedClaimAmount, "pending withdraws should be net of management fee");

    vm.prank(manager);
    cdoEpoch.startEpoch();

    uint256 feeReceiverBalPre = underlying.balanceOf(TL_MULTISIG);
    deal(defaultUnderlying, borrower, cdoEpoch.expectedEpochInterest() + IdleCreditVault(address(strategy)).pendingWithdraws());
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    assertEq(underlying.balanceOf(TL_MULTISIG) - feeReceiverBalPre, expectedMgmtFee, "fee receiver got wrong upfront management fee");

    uint256 balPre = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    assertEq(underlying.balanceOf(address(this)) - balPre, expectedClaimAmount, "claim amount should stay net of management fee");
  }

  function testRequestWithdrawChargesPerformanceFeeAfterManagementFee() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 perfFeeRate = 10_000; // 10%
    uint256 mgmtFeeRate = 1_000; // 1%

    _setFeeParams(TL_MULTISIG, perfFeeRate, FULL_ALLOC, cdoEpoch.managementFee());
    _setManagementFee(mgmtFeeRate);

    uint256 trancheAmount = idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    uint256 principal = _navForShares(address(AAtranche), trancheAmount);
    uint256 interest = _calcInterestWithdrawRequest(principal, address(AAtranche));
    uint256 expectedMgmtFee = _calcManagementFee(principal, mgmtFeeRate, _withdrawRequestManagementFeeDuration());
    uint256 expectedPerfFee = (interest - expectedMgmtFee) * perfFeeRate / FULL_ALLOC;
    uint256 expectedClaimAmount = principal + interest - expectedMgmtFee - expectedPerfFee;

    uint256 requested = cdoEpoch.requestWithdraw(trancheAmount, address(AAtranche));

    assertEq(requested, expectedClaimAmount, "withdraw perf fee should be charged after management fee");
    assertEq(cdoEpoch.pendingWithdrawFees(), expectedMgmtFee + expectedPerfFee, "pending fees should include net performance fee");
    assertEq(IdleCreditVault(address(strategy)).pendingWithdraws(), expectedClaimAmount, "pending withdraws should be net of all fees");
  }

  function testRequestWithdrawDuringBufferChargesRemainingBufferManagementFee() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 mgmtFeeRate = 1_000; // 1%

    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());

    uint256 trancheAmount = idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    _setManagementFee(mgmtFeeRate);

    uint256 principal = _navForShares(address(AAtranche), trancheAmount);
    (uint256 netInterest, ) = _calcInterestForTranche(address(AAtranche), trancheAmount);
    uint256 expectedMgmtFee = _calcManagementFee(
      principal,
      mgmtFeeRate,
      _withdrawRequestManagementFeeDuration()
    );
    uint256 expectedClaimAmount = principal + netInterest - expectedMgmtFee;

    uint256 requested = cdoEpoch.requestWithdraw(trancheAmount, address(AAtranche));

    assertEq(requested, expectedClaimAmount, "withdraw receipt should include remaining-buffer management fee");
    assertEq(cdoEpoch.pendingWithdrawFees(), expectedMgmtFee, "pending fees should include remaining-buffer management fee");
  }

  function testApr0RequestChargesManagementFeeUpfront() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 poolInterest = 100 * ONE_SCALE;
    uint256 mgmtFeeRate = 1_000; // 1%

    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);

    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    _forceLastEpochAprToZero();
    _setManagementFee(mgmtFeeRate);

    uint256 trancheReq = IERC20(AAtranche).balanceOf(address(this)) / 2;
    uint256 principal = trancheReq * cdoEpoch.tranchePrice(address(AAtranche)) / ONE_TRANCHE_TOKEN;
    uint256 expectedMgmtFee = _calcManagementFee(principal, mgmtFeeRate, _withdrawRequestManagementFeeDuration());
    uint256 expectedPrincipal = principal - expectedMgmtFee;
    uint256 requested = cdoEpoch.requestWithdraw(trancheReq, address(AAtranche));
    uint256 poolPrincipal = cdoEpoch.getContractValue();

    assertEq(requested, expectedPrincipal, "apr0 receipt principal should be haircut by management fee");
    assertEq(cdoEpoch.pendingWithdrawFees(), expectedMgmtFee, "apr0 management fee should be booked in pending withdraw fees");
    assertEq(IdleCreditVault(address(strategy)).apr0TotalPrincipal(), expectedPrincipal, "apr0 principal bucket should be net of management fee");

    _startEpochAndCheckPrices(1);
    poolPrincipal = cdoEpoch.getContractValue();

    uint256 feeReceiverBalPre = underlying.balanceOf(TL_MULTISIG);
    uint256 grossInterest = poolInterest + expectedMgmtFee;
    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 expectedLiveMgmtFee = cdoEpoch.unclaimedFees() + _calcManagementFee(poolPrincipal, mgmtFeeRate, block.timestamp - cdoEpoch.latestHarvestBlock());
    uint256 pendingWithdraws = IdleCreditVault(address(strategy)).pendingWithdraws();
    deal(defaultUnderlying, borrower, grossInterest + pendingWithdraws + amount);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, grossInterest);

    uint256 balBefore = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    uint256 balAfter = underlying.balanceOf(address(this));

    uint256 expectedWithdrawInterest = _calcApr0NetForPrincipal(poolInterest, poolPrincipal, expectedPrincipal, expectedPrincipal, cdoEpoch.fee());
    assertApproxEqAbs(
      underlying.balanceOf(TL_MULTISIG) - feeReceiverBalPre, expectedMgmtFee + expectedLiveMgmtFee, 5, 'fee receiver got wrong apr0 management fee'
    );
    assertApproxEqAbs(balAfter - balBefore, expectedPrincipal + expectedWithdrawInterest, 5, 'apr0 claim should use post-fee principal');
  }

  // function testMaxInstantWithdrawable() external {
  //   assertEq(cdoEpoch.maxWithdrawableInstant(address(this), idleCDO.AATranche()), 0, 'maxWithdrawableInstant AA is wrong');
  //   assertEq(cdoEpoch.maxWithdrawableInstant(address(this), idleCDO.BBTranche()), 0, 'maxWithdrawableInstant BB is wrong');

  //   // make a deposit
  //   uint256 amount = 10000 * ONE_SCALE;
  //   idleCDO.depositAA(amount);
  //   _transferBurnedTrancheTokens(address(this), true);

  //   assertEq(cdoEpoch.maxWithdrawableInstant(address(this), idleCDO.AATranche()), amount, 'maxWithdrawableInstant is wrong');
  // }

  function testStartEpoch() external {
    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;
    uint256 totAmount = amount * 2 * ONE_SCALE;

    // AARatio 50%
    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);

    // start epoch
    _toggleEpoch(true, 0, 0);
    uint256 time = block.timestamp;

    // check that manager cannot call startEpoch again
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.startEpoch();

    assertEq(cdoEpoch.isEpochRunning(), true, 'epoch is not running');
    assertEq(cdoEpoch.paused(), true, 'cdo is not paused');
    assertEq(cdoEpoch.allowAAWithdrawRequest(), false, 'allowAAWithdrawRequest is wrong');
    assertEq(cdoEpoch.allowBBWithdrawRequest(), false, 'allowBBWithdrawRequest is wrong');
    assertEq(
      cdoEpoch.expectedEpochInterest(),
      _scaleAprWithBuffer(initialProvidedApr / 100) * totAmount * cdoEpoch.epochDuration() / (365 days * ONE_TRANCHE_TOKEN),
      'expectedEpochInterest is wrong'
    );
    assertEq(cdoEpoch.epochEndDate(), time + cdoEpoch.epochDuration(), 'epochEndDate is wrong');
    assertEq(cdoEpoch.instantWithdrawDeadline(), time + cdoEpoch.instantWithdrawDelay(), 'instantWithdrawDeadline is wrong');
    assertEq(IERC20Detailed(strategyToken).balanceOf(address(idleCDO)), totAmount, 'strategyToken bal in cdo is wrong');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(borrower), totAmount, 'funds are not sent to borrower');
  }

  function testStartEpochWithoutWaitingBuffer() external {
    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);

    // start epoch
    _toggleEpoch(true, 0, 0);

    // stop epoch
    _toggleEpoch(false, 1e18, _expectedFundsEndEpoch());

    // check that manager cannot call startEpoch again without waiting for the buffer period
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.startEpoch();
  }

  function testStartEpochWithSpecificData() external {
    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;
    uint256 totAmount = amount * 2 * ONE_SCALE;

    // AARatio 50%
    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);

    vm.startPrank(manager);
    IdleCreditVault(address(strategy)).setAprs(initialProvidedApr, 10e18); // 10%
    cdoEpoch.setEpochParams(365 days, 5 days);
    vm.stopPrank();

    // start epoch
    _toggleEpoch(true, 0, 0);
    assertEq(cdoEpoch.expectedEpochInterest(), totAmount / 10, 'expectedEpochInterest with specific data is wrong');
  }

  struct MidEpochDepositExpectations {
    uint256 expectedMinted;
    uint256 interest;
    uint256 expectedInterest;
    uint256 lastNAVTranche;
  }

  struct MidEpochFeeExpectations {
    uint256 expectedMinted;
    uint256 expectedInterest;
    uint256 expectedDepositInterest;
    uint256 accruedMgmtFee;
    uint256 navAfterCheckpoint;
    uint256 expectedExistingFinal;
    uint256 expectedTotalFinal;
    uint256 expectedUserFinal;
    uint256 expectedFees;
  }

  struct StopEpochMintPre {
    uint256 priceAA;
    uint256 aaSupply;
    uint256 aaNav;
    uint256 ratio;
    uint256 strategyTokenBal;
    uint256 strategyUnderlying;
    uint256 feeReceiverAA;
    uint256 feeReceiverUnderlying;
  }

  struct Apr0Calc {
    uint256 apr0Net;
    uint256 poolGross;
    uint256 totalFees;
    uint256 netInterest;
  }

  struct DefaultRecoveryFuzzState {
    uint256 amountAA;
    uint256 amountBB;
    uint256 pendingAmountAA;
    uint256 pendingAmountBB;
    uint256 pendingBasisAA;
    uint256 pendingBasisBB;
    uint256 savedAA;
    uint256 savedBB;
    uint256 activeBasis;
    uint256 activeBBBasis;
    uint256 recovered;
    uint256 recoveryPrice;
  }

  struct DefaultRecoveryUsers {
    address activeAA;
    address activeBB;
    address pendingAA;
    address pendingBB;
  }

  struct DefaultRecoveryClaimState {
    uint256 expectedAAPayout;
    uint256 expectedBBPayout;
    uint256 pendingAAPayout;
    uint256 pendingBBPayout;
    uint256 activeAAPayout;
    uint256 activeBBPayout;
  }

  function testDepositDuringEpochMintsDiscountedShares() external {
    uint256 amountAA = 10000 * ONE_SCALE;

    idleCDO.depositAA(amountAA);
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    vm.stopPrank();

    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() - (cdoEpoch.epochDuration() / 2));

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);

    address user = makeAddr('midEpoch');
    uint256 depositAmount = 1000 * ONE_SCALE;
    deal(defaultUnderlying, user, depositAmount);

    MidEpochDepositExpectations memory exp = _calcMidEpochDepositExpectations(address(AAtranche), depositAmount);
    uint256 borrowerBal = IERC20Detailed(defaultUnderlying).balanceOf(borrower);
    uint256 strategyTokenBal = IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch));

    vm.startPrank(user);
    IERC20Detailed(defaultUnderlying).approve(address(cdoEpoch), depositAmount);
    uint256 minted = cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));
    vm.stopPrank();

    // Projecting the complete ending NAV can move one underlying unit between rounded gains.
    assertApproxEqAbs(minted, exp.expectedMinted, ONE_TRANCHE / ONE_SCALE, 'minted exceeds rounding tolerance');
    assertEq(IERC20(address(AAtranche)).balanceOf(user), minted, 'user tranche balance is wrong');
    assertEq(cdoEpoch.expectedEpochInterest(), exp.expectedInterest + exp.interest, 'expectedEpochInterest is wrong');
    assertEq(cdoEpoch.lastNAVAA(), exp.lastNAVTranche + depositAmount, 'lastNAVAA is wrong');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(borrower) - borrowerBal, depositAmount, 'borrower funds are wrong');
    assertEq(IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch)) - strategyTokenBal, depositAmount, 'strategy token balance is wrong');
  }

  function testDepositDuringEpochNumericalAA() external {
    // 10% apr, 365-day epoch, no buffer
    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(10e18, 10e18);
    vm.stopPrank();

    uint256 initialDeposit = 1000 * ONE_SCALE;
    idleCDO.depositAA(initialDeposit);
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    vm.stopPrank();

    _startEpochAndCheckPrices(0);
    uint256 expectedEpochInterest = 100 * ONE_SCALE;
    assertEq(cdoEpoch.expectedEpochInterest(), expectedEpochInterest, 'expectedEpochInterest pre deposit is wrong');

    // Halfway through the epoch
    vm.warp(cdoEpoch.epochEndDate() - (cdoEpoch.epochDuration() / 2));

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);

    address user = makeAddr('midEpochNumeric');
    uint256 depositAmount = 1000 * ONE_SCALE;
    deal(defaultUnderlying, user, depositAmount);

    // 1000 USDC deposit halfway through a 10% APR epoch earns 50 USDC
    uint256 expectedDepositInterest = 50 * ONE_SCALE;
    // minted = (1050 / 1100) * 1000e18 = 954.545454545454545454e18 (rounded down)
    uint256 expectedMinted = 954545454545454545454;

    uint256 borrowerBal = IERC20Detailed(defaultUnderlying).balanceOf(borrower);
    uint256 strategyTokenBal = IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch));

    vm.startPrank(user);
    IERC20Detailed(defaultUnderlying).approve(address(cdoEpoch), depositAmount);
    uint256 minted = cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));
    vm.stopPrank();
    
    assertEq(minted, expectedMinted, 'minted is wrong');
    assertEq(IERC20(address(AAtranche)).balanceOf(user), expectedMinted, 'user tranche balance is wrong');
    assertEq(cdoEpoch.expectedEpochInterest(), expectedEpochInterest + expectedDepositInterest, 'expectedEpochInterest is wrong');
    assertEq(cdoEpoch.lastNAVAA(), initialDeposit + depositAmount, 'lastNAVAA is wrong');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(borrower) - borrowerBal, depositAmount, 'borrower funds are wrong');
    assertEq(IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch)) - strategyTokenBal, depositAmount, 'strategy token balance is wrong');

    // stopEpoch
    _toggleEpoch(false, 10e18, _expectedFundsEndEpoch());
    uint256 price = cdoEpoch.virtualPrice(address(AAtranche));
    // value for new user should be 1050
    uint256 userValue = expectedMinted * price / ONE_TRANCHE_TOKEN;
    assertApproxEqAbs(userValue, 1050 * ONE_SCALE, 1, 'user tranche value is wrong');
    // old depositor value should be 1100
    uint256 oldDepositorBal = IERC20(address(AAtranche)).balanceOf(address(this));
    uint256 oldDepositorValue = oldDepositorBal * price / ONE_TRANCHE_TOKEN;
    assertApproxEqAbs(oldDepositorValue, 1100 * ONE_SCALE, 1, 'old depositor tranche value is wrong');
    assertApproxEqAbs(cdoEpoch.getContractValue(), 2150 * ONE_SCALE, 2, 'contract value is wrong');
  }

  function testDepositDuringEpochNumericalAAWithFees() external {
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    // 10% apr, 365-day epoch, no buffer
    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(10e18, 10e18);
    vm.stopPrank();

    uint256 initialDeposit = 1000 * ONE_SCALE;
    idleCDO.depositAA(initialDeposit);
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    vm.stopPrank();

    _startEpochAndCheckPrices(0);
    uint256 expectedEpochInterest = 100 * ONE_SCALE;
    assertEq(cdoEpoch.expectedEpochInterest(), expectedEpochInterest, 'expectedEpochInterest pre deposit is wrong');

    // Halfway through the epoch
    vm.warp(cdoEpoch.epochEndDate() - (cdoEpoch.epochDuration() / 2));

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);

    address user = makeAddr('midEpochFee');
    uint256 depositAmount = 1000 * ONE_SCALE;
    deal(defaultUnderlying, user, depositAmount);

    // 1000 USDC deposit halfway through a 10% APR epoch earns 50 USDC (gross)
    uint256 expectedDepositInterest = 50 * ONE_SCALE;
    // minted = (1045 / 1090) * 1000e18 = 958.715596330275229357e18 (rounded down)
    uint256 expectedMinted = 958715596330275229357;
    // total gross interest = 150, fee = 10% => net interest = 135
    // price = 2135 / 1958.715596330275229357 (rounded down)
    uint256 expectedPriceAfter = 1090000;
    uint256 expectedFee = 15 * ONE_SCALE;

    uint256 feeReceiverBal = IERC20Detailed(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver());

    vm.startPrank(user);
    IERC20Detailed(defaultUnderlying).approve(address(cdoEpoch), depositAmount);
    uint256 minted = cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));
    vm.stopPrank();

    assertEq(minted, expectedMinted, 'minted is wrong');
    assertEq(cdoEpoch.expectedEpochInterest(), expectedEpochInterest + expectedDepositInterest, 'expectedEpochInterest is wrong');

    _toggleEpoch(false, initialProvidedApr, _expectedFundsEndEpoch());

    uint256 price = cdoEpoch.virtualPrice(address(AAtranche));
    assertEq(price, expectedPriceAfter, 'AA price after stop epoch is wrong');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver()) - feeReceiverBal, expectedFee, 'feeReceiver fee is wrong');

    // value for new user should be 1050 - 5 of fees = 1045
    uint256 userValue = expectedMinted * price / ONE_TRANCHE_TOKEN;
    assertApproxEqAbs(userValue, 1045 * ONE_SCALE, 1, 'user tranche value is wrong');
    // old depositor value should be 1100 - 10 of fees = 1090
    uint256 oldDepositorBal = IERC20(address(AAtranche)).balanceOf(address(this));
    uint256 oldDepositorValue = oldDepositorBal * price / ONE_TRANCHE_TOKEN;
    assertApproxEqAbs(oldDepositorValue, 1090 * ONE_SCALE, 1, 'old depositor tranche value is wrong');
    assertApproxEqAbs(cdoEpoch.getContractValue(), 2135 * ONE_SCALE, 2, 'contract value is wrong');
  }

  function testDepositDuringEpochChargesManagementFeeWithZeroPerfFee() external {
    uint256 mgmtFeeRate = 1_000; // 1%

    // 10% apr, 365-day epoch, no buffer
    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(10e18, 10e18);
    vm.stopPrank();

    uint256 initialDeposit = 1000 * ONE_SCALE;
    idleCDO.depositAA(initialDeposit);
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    vm.stopPrank();

    _startEpochAndCheckPrices(0);
    _setFeeParams(cdoEpoch.feeReceiver(), cdoEpoch.fee(), cdoEpoch.feeSplit(), mgmtFeeRate);

    uint256 remaining = cdoEpoch.epochDuration() / 2;
    vm.warp(cdoEpoch.epochEndDate() - remaining);

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);

    address user = makeAddr('midEpochMgmtFee');
    uint256 depositAmount = 1000 * ONE_SCALE;
    deal(defaultUnderlying, user, depositAmount);

    MidEpochFeeExpectations memory exp = _calcMidEpochFeeExpectations(initialDeposit, depositAmount, mgmtFeeRate, 0, remaining);

    uint256 feeReceiverBal = IERC20Detailed(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver());

    vm.startPrank(user);
    IERC20Detailed(defaultUnderlying).approve(address(cdoEpoch), depositAmount);
    uint256 minted = cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));
    vm.stopPrank();

    assertEq(minted, exp.expectedMinted, 'minted is wrong');
    assertEq(cdoEpoch.expectedEpochInterest(), exp.expectedInterest + exp.expectedDepositInterest, 'expectedEpochInterest is wrong');
    assertEq(cdoEpoch.lastNAVAA(), exp.navAfterCheckpoint + depositAmount, 'lastNAVAA is wrong');
    assertEq(cdoEpoch.unclaimedFees(), exp.accruedMgmtFee, 'accrued management fee is wrong');

    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch());
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(10e18, 0);

    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver()) - feeReceiverBal, exp.expectedFees, 'feeReceiver fee is wrong');
    assertEq(cdoEpoch.lastEpochInterest(), exp.expectedInterest + exp.expectedDepositInterest - exp.expectedFees, 'lastEpochInterest is wrong');
    assertApproxEqAbs(cdoEpoch.getContractValue(), exp.expectedTotalFinal, 2, 'contract value is wrong');

    uint256 price = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 userValue = minted * price / ONE_TRANCHE_TOKEN;
    assertApproxEqAbs(userValue, exp.expectedUserFinal, 1000, 'user tranche value is wrong');
    uint256 oldDepositorBal = IERC20(address(AAtranche)).balanceOf(address(this));
    uint256 oldDepositorValue = oldDepositorBal * price / ONE_TRANCHE_TOKEN;
    assertApproxEqAbs(oldDepositorValue, exp.expectedExistingFinal, 1000, 'old depositor tranche value is wrong');
  }

  function testDepositDuringEpochChargesManagementAndPerformanceFees() external {
    uint256 mgmtFeeRate = 1_000; // 1%
    uint256 perfFeeRate = 10_000; // 10%

    _setFeeParams(TL_MULTISIG, perfFeeRate, FULL_ALLOC, cdoEpoch.managementFee());

    // 10% apr, 365-day epoch, no buffer
    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(10e18, 10e18);
    vm.stopPrank();

    uint256 initialDeposit = 1000 * ONE_SCALE;
    idleCDO.depositAA(initialDeposit);
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    vm.stopPrank();

    _startEpochAndCheckPrices(0);
    _setFeeParams(cdoEpoch.feeReceiver(), cdoEpoch.fee(), cdoEpoch.feeSplit(), mgmtFeeRate);

    uint256 remaining = cdoEpoch.epochDuration() / 2;
    vm.warp(cdoEpoch.epochEndDate() - remaining);

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);

    address user = makeAddr('midEpochBothFees');
    uint256 depositAmount = 1000 * ONE_SCALE;
    deal(defaultUnderlying, user, depositAmount);

    MidEpochFeeExpectations memory exp = _calcMidEpochFeeExpectations(initialDeposit, depositAmount, mgmtFeeRate, perfFeeRate, remaining);

    uint256 feeReceiverBal = IERC20Detailed(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver());

    vm.startPrank(user);
    IERC20Detailed(defaultUnderlying).approve(address(cdoEpoch), depositAmount);
    uint256 minted = cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));
    vm.stopPrank();

    assertEq(minted, exp.expectedMinted, 'minted is wrong');
    assertEq(cdoEpoch.expectedEpochInterest(), exp.expectedInterest + exp.expectedDepositInterest, 'expectedEpochInterest is wrong');
    assertEq(cdoEpoch.lastNAVAA(), exp.navAfterCheckpoint + depositAmount, 'lastNAVAA is wrong');
    assertEq(cdoEpoch.unclaimedFees(), exp.accruedMgmtFee, 'accrued management fee is wrong');

    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch());
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(10e18, 0);

    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver()) - feeReceiverBal, exp.expectedFees, 'feeReceiver fee is wrong');
    assertEq(cdoEpoch.lastEpochInterest(), exp.expectedInterest + exp.expectedDepositInterest - exp.expectedFees, 'lastEpochInterest is wrong');
    assertApproxEqAbs(cdoEpoch.getContractValue(), exp.expectedTotalFinal, 2, 'contract value is wrong');

    uint256 price = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 userValue = minted * price / ONE_TRANCHE_TOKEN;
    assertApproxEqAbs(userValue, exp.expectedUserFinal, 1000, 'user tranche value is wrong');
    uint256 oldDepositorBal = IERC20(address(AAtranche)).balanceOf(address(this));
    uint256 oldDepositorValue = oldDepositorBal * price / ONE_TRANCHE_TOKEN;
    assertApproxEqAbs(oldDepositorValue, exp.expectedExistingFinal, 1000, 'old depositor tranche value is wrong');
  }

  /// @notice Mid-epoch projections match settlement across the full epoch's management-fee threshold.
  /// @param regime Selects gross existing interest of 5, 9.9 or 20 against 9.9 of future management fees.
  /// @param minted Whether fees are settled with tranche shares instead of available borrower cash.
  function testDepositDuringEpochProjectionAtFeeThreshold(uint256 regime, bool minted) external {
    regime = bound(regime, 0, 2);
    uint256 apr = regime == 0 ? 0.5e18 : regime == 1 ? 0.99e18 : 2e18;
    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(apr, apr);
    vm.stopPrank();
    idleCDO.depositAA(1_000 * ONE_SCALE);
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    cdoEpoch.setIsInterestMinted(minted);
    vm.stopPrank();
    _startEpochAndCheckPrices(0);
    _setFeeParams(TL_MULTISIG, 10_000, FULL_ALLOC, 2_000);
    vm.warp(cdoEpoch.epochEndDate() - 182.5 days);

    MidEpochFeeExpectations memory exp;
    exp.expectedInterest = regime == 0 ? 5_000_000 : regime == 1 ? 9_900_000 : 20_000_000;
    // First-half fees are 10. Remaining fees are 9.9 before entry and 19.9 after entry.
    exp.expectedExistingFinal = 990_000_000 + exp.expectedInterest - 9_900_000;
    if (exp.expectedInterest > 19_900_000) exp.expectedExistingFinal -= (exp.expectedInterest - 19_900_000) / 10;
    uint256 gross = exp.expectedInterest + exp.expectedInterest / 2;
    uint256 performance = gross > 29_900_000 ? (gross - 29_900_000) / 10 : 0;
    exp.expectedTotalFinal = 1_990_000_000 + gross - 19_900_000 - performance;
    exp.expectedUserFinal = exp.expectedTotalFinal - exp.expectedExistingFinal;
    exp.expectedFees = 29_900_000 + performance;
    exp.expectedMinted = exp.expectedUserFinal * AAtranche.totalSupply() / exp.expectedExistingFinal;
    address entrant = makeAddr('fee-threshold-entrant');
    deal(defaultUnderlying, entrant, 1_000 * ONE_SCALE, true);
    vm.startPrank(entrant);
    underlying.approve(address(cdoEpoch), 1_000 * ONE_SCALE);
    uint256 issued = cdoEpoch.depositDuringEpoch(1_000 * ONE_SCALE, address(AAtranche));
    vm.stopPrank();
    assertEq(issued, exp.expectedMinted, 'projection minted the wrong entitlement');
    uint256 receiverBalance = underlying.balanceOf(TL_MULTISIG);
    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch(), true);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(apr, 0);
    // Exact NAV ratios avoid confusing the six-decimal displayed price with the final entitlement.
    assertApproxEqAbs(issued * cdoEpoch.lastNAVAA() / AAtranche.totalSupply(), exp.expectedUserFinal, 2, 'entrant settlement differs from projection');
    assertApproxEqAbs(AAtranche.balanceOf(address(this)) * cdoEpoch.lastNAVAA() / AAtranche.totalSupply(), exp.expectedExistingFinal, 2, 'existing holder settlement differs from projection');
    uint256 charged = cdoEpoch.unclaimedFees() + underlying.balanceOf(TL_MULTISIG) - receiverBalance;
    charged += AAtranche.balanceOf(TL_MULTISIG) * cdoEpoch.lastNAVAA() / AAtranche.totalSupply();
    assertApproxEqAbs(charged, exp.expectedFees, 1, 'settlement charged different fees');
    assertFalse(cdoEpoch.defaulted(), 'fee threshold blocked settlement');
  }

  /// @notice Multi-tranche fixed-split vaults reject mid-epoch deposits even after BB withdraws.
  function testDepositDuringEpochRejectedForMultiTrancheFixedSplit() external {
    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(10e18, 10e18);
    vm.stopPrank();
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    vm.stopPrank();
    stdstore.target(address(cdoEpoch)).sig(cdoEpoch.trancheAPRSplitRatio.selector).checked_write(80_000);
    idleCDO.depositAA(1_000 * ONE_SCALE);
    idleCDO.depositBB(100 * ONE_SCALE);
    cdoEpoch.requestWithdraw(0, address(BBtranche));
    _startEpochAndCheckPrices(0);

    address entrant = makeAddr('junior-adjustment-entrant');
    deal(defaultUnderlying, entrant, 1_000 * ONE_SCALE, true);
    vm.startPrank(entrant);
    underlying.approve(address(cdoEpoch), 1_000 * ONE_SCALE);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.depositDuringEpoch(1_000 * ONE_SCALE, address(AAtranche));
    vm.stopPrank();

    // Closing BB deposits does not lift the guard while locked BB shares remain outstanding.
    vm.prank(owner);
    cdoEpoch.setBBDepositEnabled(false);
    vm.prank(entrant);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.depositDuringEpoch(1_000 * ONE_SCALE, address(AAtranche));
  }

  /// @notice A full circulating withdrawal leaves the production minimum shares backing residual NAV.
  /// @param junior Whether the funded tranche is BB rather than AA.
  function testFullCirculatingWithdrawalKeepsMinimumShares(bool junior) external {
    IdleCDOTranche tranche = junior ? BBtranche : AAtranche;
    if (junior) idleCDO.depositBB(1_000 * ONE_SCALE);
    else idleCDO.depositAA(1_000 * ONE_SCALE);
    assertEq(tranche.balanceOf(address(1)), 1_000, 'minimum shares were not locked');
    cdoEpoch.requestWithdraw(0, address(tranche));
    assertEq(tranche.balanceOf(address(this)), 0, 'circulating shares remain');
    assertEq(tranche.totalSupply(), 1_000, 'locked shares were removed');
    assertEq(junior ? cdoEpoch.lastNAVBB() : cdoEpoch.lastNAVAA(), 1, 'residual NAV is not backed by locked shares');
  }

  function testDepositDuringEpochNumericalFullBuffer() external {
    // 10% apr, 1-year epoch, 1-year buffer (scaled apr = 20%)
    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 365 days);
    IdleCreditVault(address(strategy)).setAprs(10e18, _scaleAprWithBuffer(10e18));
    vm.stopPrank();

    uint256 initialDeposit = 1000 * ONE_SCALE;
    idleCDO.depositAA(initialDeposit);
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    vm.stopPrank();

    _startEpochAndCheckPrices(0);
    uint256 expectedEpochInterest = 200 * ONE_SCALE;
    assertEq(cdoEpoch.expectedEpochInterest(), expectedEpochInterest, 'expectedEpochInterest pre deposit is wrong');

    // Halfway through the epoch
    vm.warp(cdoEpoch.epochEndDate() - (cdoEpoch.epochDuration() / 2));

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);

    address user = makeAddr('midEpochFullBuffer');
    uint256 depositAmount = 1000 * ONE_SCALE;
    deal(defaultUnderlying, user, depositAmount);

    // 1000 USDC deposit halfway through a 1y epoch with 1y buffer earns 150 USDC
    // minted = (1150 / 1200) * 1000e18 = 958.333333333333333333e18 (rounded down)
    uint256 expectedDepositInterest = 150 * ONE_SCALE;
    uint256 expectedMinted = 958333333333333333333;
    uint256 expectedPriceAfter = 1200000;

    vm.startPrank(user);
    IERC20Detailed(defaultUnderlying).approve(address(cdoEpoch), depositAmount);
    uint256 minted = cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));
    vm.stopPrank();

    assertEq(minted, expectedMinted, 'minted is wrong');
    assertEq(cdoEpoch.expectedEpochInterest(), expectedEpochInterest + expectedDepositInterest, 'expectedEpochInterest is wrong');

    _toggleEpoch(false, initialProvidedApr, _expectedFundsEndEpoch());

    uint256 price = cdoEpoch.virtualPrice(address(AAtranche));
    assertEq(price, expectedPriceAfter, 'AA price after stop epoch is wrong');

    uint256 userValue = expectedMinted * price / ONE_TRANCHE_TOKEN;
    assertApproxEqAbs(userValue, 1150 * ONE_SCALE, 1, 'user tranche value is wrong');
    uint256 oldDepositorBal = IERC20(address(AAtranche)).balanceOf(address(this));
    uint256 oldDepositorValue = oldDepositorBal * price / ONE_TRANCHE_TOKEN;
    assertApproxEqAbs(oldDepositorValue, 1200 * ONE_SCALE, 1, 'old depositor tranche value is wrong');
    assertApproxEqAbs(cdoEpoch.getContractValue(), 2350 * ONE_SCALE, 2, 'contract value is wrong');
  }

  function _calcMidEpochFeeExpectations(uint256 initialDeposit, uint256 depositAmount, uint256 mgmtFeeRate, uint256 perfFeeRate, uint256 remaining)
    internal
    view
    returns (MidEpochFeeExpectations memory exp)
  {
    exp.expectedInterest = cdoEpoch.expectedEpochInterest();
    exp.expectedDepositInterest = _calcInterest(depositAmount) * (remaining + cdoEpoch.bufferPeriod()) / (cdoEpoch.epochDuration() + cdoEpoch.bufferPeriod());
    exp.accruedMgmtFee = _calcManagementFee(initialDeposit, mgmtFeeRate, remaining);
    exp.navAfterCheckpoint = initialDeposit - exp.accruedMgmtFee;
    uint256 existingFutureMgmtFee = _calcManagementFee(exp.navAfterCheckpoint, mgmtFeeRate, remaining);
    uint256 totalFutureMgmtFee = _calcManagementFee(exp.navAfterCheckpoint + depositAmount, mgmtFeeRate, remaining);
    uint256 existingGain = exp.expectedInterest - existingFutureMgmtFee;
    exp.expectedExistingFinal = exp.navAfterCheckpoint + existingGain - ((existingGain - exp.accruedMgmtFee) * perfFeeRate / FULL_ALLOC);
    uint256 totalGain = exp.expectedInterest + exp.expectedDepositInterest - totalFutureMgmtFee;
    uint256 perfFee = (totalGain - exp.accruedMgmtFee) * perfFeeRate / FULL_ALLOC;
    exp.expectedTotalFinal = exp.navAfterCheckpoint + depositAmount + totalGain - perfFee;
    exp.expectedUserFinal = exp.expectedTotalFinal - exp.expectedExistingFinal;
    exp.expectedFees = exp.accruedMgmtFee + totalFutureMgmtFee + perfFee;
    exp.expectedMinted = exp.expectedUserFinal * IERC20(address(AAtranche)).totalSupply() / exp.expectedExistingFinal;
  }

  function _calcMidEpochDepositExpectations(address _tranche, uint256 _amount) internal view returns (MidEpochDepositExpectations memory exp) {
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    uint256 buffer = cdoEpoch.bufferPeriod();
    uint256 interest = _calcInterest(_amount) * (cdoEpoch.epochEndDate() - block.timestamp + buffer) / (cdoEpoch.epochDuration() + buffer);
    uint256 feeComplement = FULL_ALLOC - cdoEpoch.fee();
    uint256 netExpected = expectedInterest;
    uint256 pendingFees = cdoEpoch.pendingWithdrawFees();
    if (netExpected > pendingFees) {
      netExpected -= pendingFees;
    } else {
      netExpected = 0;
    }
    uint256 trancheExpected = _calcTrancheInterestShare(netExpected * feeComplement / FULL_ALLOC, _tranche);
    uint256 trancheInterest = _calcTrancheInterestShare(interest * feeComplement / FULL_ALLOC, _tranche);
    uint256 expectedFinal = (_tranche == address(AAtranche) ? cdoEpoch.lastNAVAA() : cdoEpoch.lastNAVBB()) + trancheExpected;

    exp.expectedMinted = (_amount + trancheInterest) * IERC20(_tranche).totalSupply() / expectedFinal;
    exp.interest = interest;
    exp.expectedInterest = expectedInterest;
    exp.lastNAVTranche = _tranche == address(AAtranche) ? cdoEpoch.lastNAVAA() : cdoEpoch.lastNAVBB();
  }

  function _calcTrancheInterestShare(uint256 _interest, address _tranche) internal view returns (uint256) {
    uint256 aprRatio = _tranche == address(AAtranche) ? cdoEpoch.trancheAPRSplitRatio() : FULL_ALLOC - cdoEpoch.trancheAPRSplitRatio();
    return _interest * aprRatio / FULL_ALLOC;
  }

  function testDepositDuringEpochRejectedForBB() external {
    uint256 amountAA = 10000 * ONE_SCALE;
    uint256 amountBB = 10000 * ONE_SCALE;

    idleCDO.depositAA(amountAA);
    idleCDO.depositBB(amountBB);
    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);

    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() - (cdoEpoch.epochDuration() / 2));

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);

    address user = makeAddr('midEpochBB');
    uint256 depositAmount = 1000 * ONE_SCALE;
    deal(defaultUnderlying, user, depositAmount);

    vm.startPrank(user);
    IERC20Detailed(defaultUnderlying).approve(address(cdoEpoch), depositAmount);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.depositDuringEpoch(depositAmount, address(BBtranche));
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));
    vm.stopPrank();
  }

  function testDepositDuringEpochRevertsWhenNotRunning() external {
    uint256 depositAmount = 1000 * ONE_SCALE;
    deal(defaultUnderlying, address(this), depositAmount);
    IERC20Detailed(defaultUnderlying).approve(address(cdoEpoch), depositAmount);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));
  }

  function testDepositDuringEpochRevertsWhenAYSActive() external {
    uint256 amountAA = 10000 * ONE_SCALE;
    uint256 amountBB = 10000 * ONE_SCALE;

    idleCDO.depositAA(amountAA);
    idleCDO.depositBB(amountBB);

    _startEpochAndCheckPrices(0);

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);

    address user = makeAddr('midEpochAYS');
    uint256 depositAmount = 1000 * ONE_SCALE;
    deal(defaultUnderlying, user, depositAmount);

    vm.startPrank(user);
    IERC20Detailed(defaultUnderlying).approve(address(cdoEpoch), depositAmount);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));
    vm.stopPrank();
  }

  function testInvalidTrancheRejectedByMidEpochDepositAndWriteOff() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    vm.stopPrank();
    _startEpochAndCheckPrices(0);

    uint256 expectedInterestPre = cdoEpoch.expectedEpochInterest();
    uint256 strategyBalancePre = strategyToken.balanceOf(address(cdoEpoch));
    address invalidTranche = address(strategy);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.depositDuringEpoch(ONE_SCALE, invalidTranche);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(ONE_SCALE, invalidTranche);

    assertEq(cdoEpoch.expectedEpochInterest(), expectedInterestPre, 'invalid tranche changed expected interest');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), strategyBalancePre, 'invalid tranche changed strategy balance');
  }

  function testSetIsDepositDuringEpochDisabled() external {
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.setIsDepositDuringEpochDisabled(false);

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    assertEq(cdoEpoch.isDepositDuringEpochDisabled(), false, 'isDepositDuringEpochDisabled is wrong');

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(true);
    assertEq(cdoEpoch.isDepositDuringEpochDisabled(), true, 'isDepositDuringEpochDisabled is wrong');
  }

  function testStartEpochWithPendingInstant() external {
    vm.startPrank(manager);
    cdoEpoch.setInstantWithdrawParams(cdoEpoch.instantWithdrawDelay(), 1000, false);
    vm.stopPrank();

    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);
    
    // start epoch
    _startEpochAndCheckPrices(0);

    uint256 interest = cdoEpoch.expectedEpochInterest();
    uint256 fees = cdoEpoch.fee() * interest / FULL_ALLOC;
    // end epoch with gain, lower apr so instant withdrawal are available
    _toggleEpoch(false, initialProvidedApr / 2, _expectedFundsEndEpoch());

    // request instant withdrawals for all AA which is more than the underlyings
    uint256 requested = cdoEpoch.requestWithdraw(0, address(AAtranche));

    // start epoch
    _startEpochAndCheckPrices(1);

    // borrower did not get any funds as there were instant withdraw to fullfill first
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(borrower), 0, 'borrower got funds');
    assertEq(IdleCreditVault(address(strategy)).pendingInstantWithdraws(), requested - (interest - fees) , 'pendingInstantWithdraws is wrong');

    // skip to instant withdraw deadline
    vm.warp(block.timestamp + cdoEpoch.instantWithdrawDelay() + 1);
    // get pending instant withdraw funds from borrower
    _getInstantFunds();

    // end epoch with gain, lower apr so instant withdrawal are again available
    uint256 _expectedFunds = _expectedFundsEndEpoch();
    _toggleEpoch(false, initialProvidedApr / 4, _expectedFunds);

    // request tranche instant withdrawals for an amount which is expected funds - 1 underlying 
    cdoEpoch.requestWithdraw((_expectedFunds - ONE_SCALE) * BBtranche.totalSupply() / cdoEpoch.lastNAVBB(), address(BBtranche));
    
    // start epoch
    _startEpochAndCheckPrices(2);
    // borrower should get only 1 underlyings as the rest were used for instant withdraw
    assertApproxEqAbs(IERC20Detailed(defaultUnderlying).balanceOf(borrower), ONE_SCALE, 1, 'borrower got wrong amount of funds');

    // let's end the epoch once more with decreasing apr
    _expectedFunds = _expectedFundsEndEpoch();
    _toggleEpoch(false, initialProvidedApr / 8, _expectedFunds);

    // do some deposits
    uint256 newDeposit = amountWei;
    idleCDO.depositAA(newDeposit);

    // request another instant withdraw which is less than the underlyings available
    cdoEpoch.requestWithdraw((_expectedFunds + newDeposit - ONE_SCALE) * BBtranche.totalSupply() / cdoEpoch.lastNAVBB(), address(BBtranche));
    // start epoch
    _startEpochAndCheckPrices(2);
    // borrower should get only 1 underlyings as the rest were used for instant withdraw
    assertApproxEqAbs(IERC20Detailed(defaultUnderlying).balanceOf(borrower), ONE_SCALE, 1, 'borrower got wrong amount of funds after new deposits');
  }

  function testStartEpochWithPendingNormal() external {
    IdleCreditVault _strategy = IdleCreditVault(address(strategy));

    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    cdoEpoch.setIsAYSActive(false); // we do the test only with AA so 100% of the interest shoudl go to AA
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;
    uint256 fee = cdoEpoch.fee();
    uint256 totTVLBase = amountWei * 2;

    idleCDO.depositAA(totTVLBase / 2);
    _depositWithUser(makeAddr('user1'), totTVLBase / 2, true);
    // tot tvl = 20000

    // start epoch
    _startEpochAndCheckPrices(0);
    // We have apr = 11.37% (ie 10% + buffer) and 1 epoch = 1/10 of the year so the expected amount is amountWei * 2 * 11.37%
    uint256 interest = _calcInterest(totTVLBase);
    uint256 fees = fee * interest / FULL_ALLOC;
    uint256 feeBalPre = IERC20(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver());

    // stop epoch.
    _stopEpochAndCheckPrices(0, initialProvidedApr, interest);
    
    totTVLBase += interest - fees;

    assertEq(cdoEpoch.getContractValue(), totTVLBase, 'tvl is wrong');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver()) - feeBalPre, fees, 'fee balance is wrong on epoch 1');
    
    // we request a withdraw for all the amount of user 1
    // fee is already removed in _calcInterestForTranche
    (uint256 withdrawInterest, uint256 withdrawFees) = _calcInterestForTranche(address(AAtranche), AAtranche.balanceOf(address(this)));
    // The request preserves the difference between pro-rata interest and interest on rounded principal.
    int256 splitAdjustment = int256(_calcInterest(_navForShares(address(AAtranche), AAtranche.balanceOf(address(this)))) * cdoEpoch.epochDuration() / (cdoEpoch.epochDuration() + cdoEpoch.bufferPeriod()))
      - int256(withdrawInterest + withdrawFees);
    cdoEpoch.requestWithdraw(0, address(AAtranche));
    assertEq(_strategy.pendingWithdraws(), totTVLBase - cdoEpoch.getContractValue() + withdrawInterest, 'pendingWithdraw is wrong');

    // start epoch
    _startEpochAndCheckPrices(1);
    // expected interest is interest of the user still deposited (totTVLBase / 2 / 100, fees included) + the fee
    // of the user with a pending withdraw (we scale the interest with the buffer period as we do with the apr)
    assertEq(cdoEpoch.expectedEpochInterest(), uint256(int256(_calcInterest(cdoEpoch.getContractValue())) + splitAdjustment) + withdrawFees, 'expectedEpochInterest is wrong epoch 1');
    // stop epoch.

    // gross interest
    interest = _calcInterest(cdoEpoch.getContractValue()) + withdrawInterest + withdrawFees;
    fees = fee * interest / FULL_ALLOC;
    feeBalPre = IERC20(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver());

    // borrower should pay for pending withdraw + interest + fees + interest of the other deposit (fee included)
    // we scale the interest with the buffer period as we do with the apr
    _stopEpochAndCheckPrices(
      1, initialProvidedApr, uint256(int256(_strategy.pendingWithdraws() + fees - withdrawFees + _scaleAprWithBuffer(totTVLBase / 2 / 100)))
    );
    // _stopEpochAndCheckPrices(1, initialProvidedApr, uint256(int256(_strategy.pendingWithdraws() + fees - withdrawFees + _scaleAprWithBuffer(totTVLBase / 2 / 100)) + cdoEpoch.interestForOverUnderPerformance()));

    assertApproxEqAbs(IERC20(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver()) - feeBalPre, fees, 1, 'fee balance is wrong');
    assertEq(cdoEpoch.defaulted(), false, 'borower defaulted');

    totTVLBase = cdoEpoch.getContractValue();

    // we don't claim the requested amount and start another epoch
    // interest should not be calculated for the request not withdrawn yet
    _startEpochAndCheckPrices(2);
    assertEq(cdoEpoch.expectedEpochInterest(), _calcInterest(totTVLBase), 'expectedEpochInterest is wrong epoch 2');
    _stopEpochAndCheckPrices(2, initialProvidedApr, _calcInterest(totTVLBase));
    assertEq(cdoEpoch.defaulted(), false, 'borower defaulted on epoch 2');
  
    totTVLBase = cdoEpoch.getContractValue();

    _startEpochAndCheckPrices(3);
    assertEq(cdoEpoch.expectedEpochInterest(), _calcInterest(totTVLBase), 'expectedEpochInterest is wrong epoch 3');
    _stopEpochAndCheckPrices(3, initialProvidedApr, _calcInterest(totTVLBase));
    assertEq(cdoEpoch.defaulted(), false, 'borower defaulted on epoch 3');
  }

  function _startEpochAndCheckPrices(uint256 epochNum) internal {
    // Compare prices at the same timestamp, after buffer fees have elapsed.
    if (cdoEpoch.epochEndDate() != 0) {
      vm.warp(block.timestamp + cdoEpoch.bufferPeriod() + 1);
    }
    uint256 AAPricePre = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 BBPricePre = cdoEpoch.virtualPrice(address(BBtranche));
    vm.prank(IdleCreditVault(cdoEpoch.strategy()).manager());
    cdoEpoch.startEpoch();
    uint256 AAPricePost = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 BBPricePost = cdoEpoch.virtualPrice(address(BBtranche));
    assertApproxEqAbs(AAPricePost, AAPricePre, 1, string(abi.encodePacked('AA price is not the same after starting epoch: ', epochNum)));
    assertApproxEqAbs(BBPricePost, BBPricePre, 1, string(abi.encodePacked('BB price is not the same after starting epoch: ', epochNum)));
  }

  function _stopEpochAndCheckPrices(uint256 epochNum, uint256 newApr, uint256 funds) internal {
    // stop epoch
    uint256 AAPricePre = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 BBPricePre = cdoEpoch.virtualPrice(address(BBtranche));
    _toggleEpoch(false, newApr, funds);
    uint256 AAPricePost = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 BBPricePost = cdoEpoch.virtualPrice(address(BBtranche));
    if (IERC20(address(AAtranche)).totalSupply() > 0 && funds != 0) {
      assertGt(AAPricePost, AAPricePre, string(abi.encodePacked('AA price is not increased after stopping epoch: ', epochNum)));
    }
    if (IERC20(address(BBtranche)).totalSupply() > 0 && funds != 0) {
      assertGt(BBPricePost, BBPricePre, string(abi.encodePacked('BB price is not increased after stopping epoch: ', epochNum)));
    }
  }

  function testStopEpoch() external {
    vm.startPrank(manager);
    cdoEpoch.setInstantWithdrawParams(cdoEpoch.instantWithdrawDelay(), 1000, false);
    vm.stopPrank();
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    // check that manager cannot call stopEpoch if there is no epoch running
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialApr, 0);

    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);
    
    // start epoch
    _startEpochAndCheckPrices(0);

    // check that manager cannot call stopEpoch before end date
    vm.warp(cdoEpoch.epochEndDate() - 1);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialApr, 0);

    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    uint256 fees = cdoEpoch.fee() * expectedInterest / FULL_ALLOC;
    uint256 expectedNet = expectedInterest - fees;
    uint256 feeReceiverBal = IERC20Detailed(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver());
    uint256 strategyTokenBalPre = IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch));

    // end epoch with gain, almost same apr so normal withdrawal are available
    _stopEpochAndCheckPrices(0, initialProvidedApr - 999, _expectedFundsEndEpoch());

    assertEq(IdleCreditVault(address(strategy)).totEpochDeposits(), 0, 'totEpochDeposits is wrong');
    assertEq(IdleCreditVault(address(strategy)).epochNumber(), 1, 'epochNumber is wrong');
    assertEq(IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch)) - strategyTokenBalPre, expectedNet, 'cdo got wrong amount of strategyTokens');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(address(strategy)), expectedNet, 'strategy got wrong amount of funds');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver()) > 0, true, 'fee receiver got some fees');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver()) - feeReceiverBal, fees, 'fee receiver got wrong amount of fees');
    assertEq(cdoEpoch.unclaimedFees(), 0, 'unclaimedFees is reset');
    assertEq(cdoEpoch.lastEpochInterest(), expectedNet, 'lastEpochInterest is wrong');
    assertEq(cdoEpoch.lastEpochApr(), initialProvidedApr, 'lastEpochApr is wrong');
    assertEq(strategy.getApr(), _scaleAprWithBuffer(initialProvidedApr - 999), 'strategy apr is wrong');
    assertEq(IdleCreditVault(address(strategy)).unscaledApr(), initialProvidedApr - 999, 'strategy apr is wrong');
    assertEq(cdoEpoch.isEpochRunning(), false, 'isEpochRunning is wrong');
    assertEq(cdoEpoch.expectedEpochInterest(), 0, 'expectedEpochInterest is wrong');
    assertEq(cdoEpoch.paused(), false, 'isPaused is wrong');
    assertEq(cdoEpoch.allowAAWithdrawRequest(), true, 'allowAAWithdrawRequest is wrong');
    assertEq(cdoEpoch.allowBBWithdrawRequest(), true, 'allowBBWithdrawRequest is wrong');
    assertEq(cdoEpoch.allowInstantWithdraw(), false, 'allowInstantWithdraw is wrong');
    
    // request normal withdraw
    cdoEpoch.requestWithdraw(0, address(AAtranche));

    // start epoch
    _startEpochAndCheckPrices(1);

    uint256 pendingWithdrawFees = cdoEpoch.pendingWithdrawFees();
    expectedInterest = cdoEpoch.expectedEpochInterest();
    uint256 netExpected = expectedInterest;
    if (netExpected > pendingWithdrawFees) {
      netExpected -= pendingWithdrawFees;
    } else {
      netExpected = 0;
    }
    fees = cdoEpoch.fee() * netExpected / FULL_ALLOC + pendingWithdrawFees;
    strategyTokenBalPre = IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch));
    uint256 pending = IdleCreditVault(address(strategy)).pendingWithdraws();
    uint256 balPreStrategy = IERC20Detailed(defaultUnderlying).balanceOf(address(strategy));

    // stop epoch 
    _stopEpochAndCheckPrices(1, initialProvidedApr, _expectedFundsEndEpoch());

    // all pending withdrawals were fullfilled
    assertEq(IdleCreditVault(address(strategy)).pendingWithdraws(), 0, 'wrong value of pendingWithdraw');
    // epoch number updated
    assertEq(IdleCreditVault(address(strategy)).epochNumber(), 2, 'wrong value of epochNumber');
    // interest minus fees are sent directly to the strategy
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(address(cdoEpoch)), 0, 'cdo got wrong amount of funds with pending withdraw');
    // interest minus fees are mint as strategyTokens in the cdo
    assertEq(
      IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch)) - strategyTokenBalPre,
      expectedInterest - fees,
      'cdo got wrong amount of strategyTokens in second epoch'
    );
    // pending withdraw requests are in the strategy contract
    uint256 balPostStrategy = IERC20Detailed(defaultUnderlying).balanceOf(address(strategy));
    assertEq(balPostStrategy - balPreStrategy, pending + (expectedInterest - fees), 'strategy got wrong amount of funds with pending withdraw');
  }

  function testStopEpochMintInterestMintsStrategyTokensAndFees() external {
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    vm.prank(owner);
    IdleCreditVault(address(strategy)).setMaxApr(0);
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    vm.startPrank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;
    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);

    _startEpochAndCheckPrices(0);

    uint256 priceAAPre = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 aaSupplyPre = IERC20(address(AAtranche)).totalSupply();
    uint256 aaNavPre = cdoEpoch.lastNAVAA();
    uint256 ratioPre = cdoEpoch.trancheAPRSplitRatio();
    uint256 overrideInterest = 1000 * ONE_SCALE;
    uint256 strategyTokenBalPre = strategyToken.balanceOf(address(cdoEpoch));
    uint256 strategyUnderlyingPre = underlying.balanceOf(address(strategy));
    uint256 feeReceiverAApre = IERC20(address(AAtranche)).balanceOf(cdoEpoch.feeReceiver());
    uint256 feeReceiverUnderlyingPre = underlying.balanceOf(cdoEpoch.feeReceiver());

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, overrideInterest);

    uint256 priceAAPost = cdoEpoch.virtualPrice(address(AAtranche));
    assertGt(priceAAPost, priceAAPre, 'AA price not increased');

    uint256 feeExpected = overrideInterest * cdoEpoch.fee() / FULL_ALLOC;
    uint256 netExpected = overrideInterest - feeExpected;
    assertEq(priceAAPost, _expectedPriceFromNav(aaNavPre, aaSupplyPre, netExpected, ratioPre), 'AA price not matching interest minted');

    assertEq(IdleCreditVault(address(strategy)).epochNumber(), 1, 'epochNumber not incremented');
    assertEq(IdleCreditVault(address(strategy)).totEpochDeposits(), 0, 'totEpochDeposits not reset');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)) - strategyTokenBalPre, overrideInterest, 'strategy tokens not minted');
    assertEq(underlying.balanceOf(address(strategy)), strategyUnderlyingPre, 'strategy underlying changed');
    assertEq(cdoEpoch.lastEpochInterest(), netExpected, 'lastEpochInterest wrong');
    assertEq(underlying.balanceOf(cdoEpoch.feeReceiver()) - feeReceiverUnderlyingPre, 0, 'fee receiver got underlyings');
    uint256 priceAA = cdoEpoch.tranchePrice(address(AAtranche));
    uint256 expectedFeeShares = feeExpected * ONE_TRANCHE_TOKEN / priceAA;
    assertApproxEqAbs(
      IERC20(address(AAtranche)).balanceOf(cdoEpoch.feeReceiver()) - feeReceiverAApre, expectedFeeShares, 1, 'fee receiver tranche shares wrong'
    );
  }

  function testStopEpochMintInterestSendsAllFeesToOwnerWhenFeeSplitIsZero() external {
    _setFeeParams(TL_MULTISIG, 10000, 0, cdoEpoch.managementFee()); // 10%
    vm.prank(owner);
    IdleCreditVault(address(strategy)).setMaxApr(0);
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    vm.startPrank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;
    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);

    _startEpochAndCheckPrices(0);

    uint256 ownerAAPre = IERC20(address(AAtranche)).balanceOf(owner);
    uint256 feeReceiverAAPre = IERC20(address(AAtranche)).balanceOf(TL_MULTISIG);
    uint256 overrideInterest = 1000 * ONE_SCALE;

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, overrideInterest);

    uint256 feeExpected = overrideInterest * cdoEpoch.fee() / FULL_ALLOC;
    uint256 expectedFeeShares = feeExpected * ONE_TRANCHE_TOKEN / cdoEpoch.tranchePrice(address(AAtranche));
    assertEq(cdoEpoch.feeReceiver(), TL_MULTISIG, 'fee receiver should stay set');
    assertEq(IERC20(address(AAtranche)).balanceOf(TL_MULTISIG), feeReceiverAAPre, 'fee receiver should get no fee shares');
    assertApproxEqAbs(IERC20(address(AAtranche)).balanceOf(owner) - ownerAAPre, expectedFeeShares, 1, 'owner should receive all minted fee shares');
  }

  function testStopEpochMintInterestOverrideCanExceedExpectedInterestUpToMaxAprCap() external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    uint256 maxApr = _scaleAprWithBuffer(initialProvidedApr);
    vm.prank(owner);
    cv.setMaxApr(maxApr);
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    vm.startPrank(manager);
    cv.setAprs(0, 0);
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;
    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);

    _startEpochAndCheckPrices(0);
    assertEq(cdoEpoch.expectedEpochInterest(), 0, 'expectedEpochInterest should be 0');

    uint256 overrideInterest = _calcInterestAtApr(cdoEpoch.getContractValue(), cv.maxApr());
    assertGt(overrideInterest, cdoEpoch.expectedEpochInterest(), 'override should exceed expected interest');
    uint256 strategyTokenBalPre = strategyToken.balanceOf(address(cdoEpoch));

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, overrideInterest);

    assertEq(strategyToken.balanceOf(address(cdoEpoch)) - strategyTokenBalPre, overrideInterest, 'strategy tokens not minted up to cap');
    assertEq(cdoEpoch.lastEpochInterest(), overrideInterest, 'lastEpochInterest is wrong');
  }

  function testStopEpochMintInterestOverrideAboveMaxAprCapReverts() external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    uint256 maxApr = _scaleAprWithBuffer(initialProvidedApr);
    vm.prank(owner);
    cv.setMaxApr(maxApr);
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    vm.startPrank(manager);
    cv.setAprs(0, 0);
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;
    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);

    _startEpochAndCheckPrices(0);

    uint256 overrideInterest = _calcInterestAtApr(cdoEpoch.getContractValue(), cv.maxApr()) + 1;

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, overrideInterest);
  }

  /// @notice A Fasanara-style cash settlement caps realized yield on active and pending APR-zero principal together.
  /// @param allPending Whether all principal is waiting for withdrawal at settlement.
  function testCashInterestCapWithPendingApr0Withdrawals(bool allPending) external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    assertFalse(cdoEpoch.isInterestMinted());
    vm.prank(owner);
    cv.setMaxApr(12e18);
    vm.prank(manager);
    cv.setAprs(0, 0);
    uint256 amount = 10_000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);
    _startEpochAndCheckPrices(0);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    _setManagementFee(1_000);
    uint256 shares = AAtranche.balanceOf(address(this));
    uint256 receipt = cdoEpoch.requestWithdraw(allPending ? shares : shares / 2, address(AAtranche));
    uint256 fees = cdoEpoch.pendingWithdrawFees();
    assertGt(fees, 0, "receipt fees must be funded separately");
    assertEq(cv.apr0TotalPrincipal(), receipt, "pending APR-zero principal");
    _startEpochAndCheckPrices(1);
    vm.warp(cdoEpoch.epochEndDate());

    uint256 active = cdoEpoch.getContractValue();
    assertEq(active == 0, allPending, "active NAV after withdrawal request");
    uint256 cap = _calcInterestAtApr(active + receipt, cv.maxApr());
    uint256 payment = cap + fees;
    deal(defaultUnderlying, borrower, receipt + payment + 1, true);
    vm.startPrank(manager);
    vm.expectRevert(NotAllowed.selector);
    cdoEpoch.stopEpoch(0, payment + 1);
    // Retry at the exact cap, including fee backing and the pending receipt's share of yield.
    cdoEpoch.stopEpoch(0, payment);
    vm.stopPrank();

    assertEq(underlying.balanceOf(borrower), 1, "borrower paid cash interest and pending principal");
    uint256 balanceBefore = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    assertApproxEqAbs(underlying.balanceOf(address(this)) - balanceBefore, receipt + cap * receipt / (active + receipt), 1);
  }

  function testStopEpochMintInterestWithPendingWithdraws() external {
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);
    vm.prank(owner);
    IdleCreditVault(address(strategy)).setMaxApr(0);
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);
    vm.startPrank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;
    idleCDO.depositAA(amountWei);

    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    uint256 interest1 = 1000 * ONE_SCALE;
    cdoEpoch.stopEpoch(0, interest1);

    cdoEpoch.requestWithdraw(0, address(AAtranche));

    uint256 pending = IdleCreditVault(address(strategy)).pendingWithdraws();
    uint256 pendingFees = cdoEpoch.pendingWithdrawFees();
    assertGt(pending, 0, 'pending withdraws should be > 0');
    assertEq(pendingFees, 0, 'pending withdraw fees should be 0');

    _startEpochAndCheckPrices(1);

    uint256 apr0NetInterest;
    {
      uint256 interest2 = 500 * ONE_SCALE;
      Apr0Calc memory calc =
        _calcApr0StopEpochVals(interest2, cdoEpoch.getContractValue(), IdleCreditVault(address(strategy)).apr0TotalPrincipal(), cdoEpoch.fee());
      apr0NetInterest = calc.apr0Net;

      StopEpochMintPre memory pre;
      pre.priceAA = cdoEpoch.virtualPrice(address(AAtranche));
      pre.aaSupply = IERC20(address(AAtranche)).totalSupply();
      pre.aaNav = cdoEpoch.lastNAVAA();
      pre.ratio = cdoEpoch.trancheAPRSplitRatio();
      pre.strategyTokenBal = strategyToken.balanceOf(address(cdoEpoch));
      pre.strategyUnderlying = underlying.balanceOf(address(strategy));
      pre.feeReceiverAA = IERC20(address(AAtranche)).balanceOf(cdoEpoch.feeReceiver());
      pre.feeReceiverUnderlying = underlying.balanceOf(cdoEpoch.feeReceiver());

      deal(defaultUnderlying, borrower, pending + apr0NetInterest);
      vm.warp(cdoEpoch.epochEndDate() + 1);
      vm.prank(manager);
      cdoEpoch.stopEpoch(0, interest2);

      uint256 priceAAPost = cdoEpoch.virtualPrice(address(AAtranche));
      assertGt(priceAAPost, pre.priceAA, 'AA price not increased with pending withdraws');

      assertEq(IdleCreditVault(address(strategy)).pendingWithdraws(), 0, 'pending withdraws not cleared');
      assertEq(strategyToken.balanceOf(address(cdoEpoch)) - pre.strategyTokenBal, interest2 - calc.apr0Net, 'strategy tokens not minted for interest');
      assertEq(
        underlying.balanceOf(address(strategy)) - pre.strategyUnderlying, pending + apr0NetInterest, 'strategy underlying not updated for pending withdraws'
      );
      assertEq(underlying.balanceOf(cdoEpoch.feeReceiver()) - pre.feeReceiverUnderlying, 0, 'fee receiver got underlyings');
      assertApproxEqAbs(
        IERC20(address(AAtranche)).balanceOf(cdoEpoch.feeReceiver()) - pre.feeReceiverAA,
        calc.totalFees * pre.aaSupply / (pre.aaNav + calc.netInterest),
        1,
        'fee receiver tranche shares wrong with pending withdraws'
      );
      assertEq(cdoEpoch.lastEpochInterest(), calc.netInterest, 'lastEpochInterest wrong');
    }

    // user can claim + principal + interest1 (minus fees)
    uint256 userBalPre = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    uint256 userBalPost = underlying.balanceOf(address(this));
    assertApproxEqAbs(userBalPost - userBalPre, pending + apr0NetInterest, 1, 'claimed amount is wrong');
  }

  function testStartEpochAfterMintInterestDoesNotPullInterest() external {
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    uint256 amountWei = 10000 * ONE_SCALE;
    idleCDO.depositAA(amountWei);

    _startEpochAndCheckPrices(0);

    uint256 strategyUnderlyingPre = underlying.balanceOf(address(strategy));
    uint256 borrowerBalPre = underlying.balanceOf(borrower);
    uint256 strategyTokensBalPre = IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch));

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    uint256 interest = 100 * ONE_SCALE;
    cdoEpoch.stopEpoch(initialProvidedApr, interest);

    assertEq(IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch)) - strategyTokensBalPre, interest, 'strategy token bal of cdo did not increase');

    // interest is minted so we don't send underlyings to the borrower here
    _startEpochAndCheckPrices(1);

    assertEq(underlying.balanceOf(address(strategy)), strategyUnderlyingPre, 'strategy underlying changed');
    assertEq(underlying.balanceOf(borrower), borrowerBalPre, 'borrower got unexpected funds');
  }

  function testStopEpochMintInterestWithAprNoOverride() external {
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    uint256 amountWei = 10000 * ONE_SCALE;
    idleCDO.depositAA(amountWei);

    _startEpochAndCheckPrices(0);

    uint256 newApr = 10e18;
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(newApr, 0);

    assertEq(IdleCreditVault(address(strategy)).getApr(), _scaleAprWithBuffer(newApr), 'apr not scaled for next epoch');

    _startEpochAndCheckPrices(1);
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    assertGt(expectedInterest, 0, 'expected interest should be > 0');
    assertEq(expectedInterest, _calcInterest(cdoEpoch.getContractValue()), 'expected interest not based on apr');

    uint256 strategyTokenBalPre = strategyToken.balanceOf(address(cdoEpoch));
    uint256 strategyUnderlyingPre = underlying.balanceOf(address(strategy));
    uint256 borrowerBalPre = underlying.balanceOf(borrower);

    uint256 newAprSecond = 8e18;
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(newAprSecond, 0);

    assertEq(IdleCreditVault(address(strategy)).getApr(), _scaleAprWithBuffer(newAprSecond), 'apr not scaled for next epoch (second)');

    assertEq(strategyToken.balanceOf(address(cdoEpoch)) - strategyTokenBalPre, expectedInterest, 'strategy tokens not minted from apr');
    assertEq(underlying.balanceOf(address(strategy)), strategyUnderlyingPre, 'strategy underlying changed');
    assertEq(underlying.balanceOf(borrower), borrowerBalPre, 'borrower paid interest');
    assertEq(cdoEpoch.lastEpochInterest(), expectedInterest, 'lastEpochInterest wrong');
  }

  function testDepositDuringEpochHandlesPendingFeesGtExpected() external {
    uint256 amountAA = 10000 * ONE_SCALE;

    idleCDO.depositAA(amountAA);
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    vm.stopPrank();

    _startEpochAndCheckPrices(0);

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);

    stdstore.target(address(cdoEpoch)).sig(cdoEpoch.expectedEpochInterest.selector).checked_write(uint256(0));
    stdstore.target(address(cdoEpoch)).sig(cdoEpoch.pendingWithdrawFees.selector).checked_write(uint256(1));

    address user = makeAddr('midEpochNetExpected');
    uint256 depositAmount = 1000 * ONE_SCALE;
    deal(defaultUnderlying, user, depositAmount);

    uint256 expectedInterest = _calcInterest(depositAmount) * (cdoEpoch.epochEndDate() - block.timestamp + cdoEpoch.bufferPeriod())
      / (cdoEpoch.epochDuration() + cdoEpoch.bufferPeriod());

    vm.startPrank(user);
    IERC20Detailed(defaultUnderlying).approve(address(cdoEpoch), depositAmount);
    cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));
    vm.stopPrank();
    assertApproxEqAbs(cdoEpoch.expectedEpochInterest(), expectedInterest, 1, 'expectedEpochInterest not updated');
  }

  function testStopEpochWithInterest() external {
    vm.startPrank(manager);
    cdoEpoch.setInstantWithdrawParams(cdoEpoch.instantWithdrawDelay(), 1000, true);
    vm.stopPrank();

    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;
    IdleCreditVault _strategy = IdleCreditVault(address(strategy));

    // AARatio 50%
    idleCDO.depositAA(amountWei / 2);
    idleCDO.depositBB(amountWei / 2);
    
    // start epoch
    _startEpochAndCheckPrices(0);

    // skip to end date
    vm.warp(cdoEpoch.epochEndDate() + 1);

    // An override cannot change the quoted rate, including a change to zero.
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr / 2, ONE_SCALE);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, ONE_SCALE);

    // stop epoch normally
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    // instant withdraw are disabled so this is a normal withdraw request
    cdoEpoch.requestWithdraw(0, address(AAtranche));
    uint256 pendingWithdrawFee = cdoEpoch.pendingWithdrawFees();
    uint256 pendingWithdraw = _strategy.pendingWithdraws();
    assertEq(pendingWithdrawFee > 0, true, 'pendingWithdrawFees are wrong');

    // start new epoch
    _startEpochAndCheckPrices(1);

    // cannot stop the epoch with an amount of interest less then pendingWithdrawFee
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, pendingWithdrawFee - 1);

    // Fund the fixed receipt separately from 100 underlying of active interest and booked receipt fees.
    uint256 interest = ONE_SCALE * 100;
    deal(defaultUnderlying, borrower, interest + pendingWithdraw + pendingWithdrawFee);
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, interest + pendingWithdrawFee);

    assertEq(cdoEpoch.lastEpochInterest(), 90 * ONE_SCALE, 'lastEpochInterest is wrong');
    assertEq(_strategy.getApr(), _scaleAprWithBuffer(initialProvidedApr), 'scaled APR changed');
    assertEq(cdoEpoch.pendingWithdrawFees(), 0, 'pendingWithdrawFees must be 0');
  }

  function testStopEpochWithDefault() external {
    vm.startPrank(manager);
    cdoEpoch.setInstantWithdrawParams(cdoEpoch.instantWithdrawDelay(), 1000, false);
    vm.stopPrank();
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);
    
    // start epoch
    _startEpochAndCheckPrices(0);

    // end epoch with no enough funds to cover interest payment
    _toggleEpoch(false, initialProvidedApr, _expectedFundsEndEpoch() - 1);

    _checkDefault();
    assertEq(cdoEpoch.allowInstantWithdraw(), true, 'allowInstantWithdraw is wrong');
    assertEq(cdoEpoch.isEpochRunning(), false, 'isEpochRunning is wrong');
  }
  
  /// @notice A funded instant receipt remains claimable when the borrower later defaults at epoch stop.
  function testFundedInstantWithdrawRemainsClaimableAfterStopEpochDefault() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 mintedAA = idleCDO.depositAA(amount);
    idleCDO.depositBB(amount);

    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr / 2, _expectedFundsEndEpoch());

    uint256 requested = cdoEpoch.requestWithdraw(mintedAA / 2, address(AAtranche));
    _startEpochAndCheckPrices(1);
    vm.warp(cdoEpoch.instantWithdrawDeadline() + 1);
    _getInstantFunds();

    assertEq(IdleCreditVault(address(strategy)).pendingInstantWithdraws(), 0, 'instant request should be fully funded');

    _toggleEpoch(false, initialProvidedApr / 2, _expectedFundsEndEpoch() - 1);
    _checkDefault();
    assertEq(cdoEpoch.allowInstantWithdraw(), true, 'funded instant claims should remain enabled');

    uint256 balPre = underlying.balanceOf(address(this));
    cdoEpoch.claimInstantWithdrawRequest();

    assertEq(underlying.balanceOf(address(this)) - balPre, requested, 'funded instant claim amount is wrong');
    assertEq(IdleCreditVault(address(strategy)).instantWithdrawsRequests(address(this)), 0, 'instant request was not cleared');
  }

  function testStopEpochDefaultWaivesAccruedManagementFees() external {
    uint256 amount = 10_000 * ONE_SCALE;
    _setManagementFee(1_000);
    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    _toggleEpoch(false, initialProvidedApr, 0);

    _checkDefault();
    uint256 accruedFees = cdoEpoch.unclaimedFees();
    assertGt(accruedFees, 0, 'default should checkpoint elapsed management fees');
    uint256 feeReceiverPre = underlying.balanceOf(idleCDO.feeReceiver());
    uint256 netBasis = cdoEpoch.getContractValue() + cdoEpoch.expectedEpochInterest();
    uint256 fullRecovery = netBasis + accruedFees;
    deal(defaultUnderlying, manager, fullRecovery);
    vm.startPrank(manager);
    underlying.approve(address(strategy), fullRecovery);
    cdoEpoch.finalizeDefault(fullRecovery, manager);
    vm.stopPrank();

    assertEq(cdoEpoch.managementFee(), 0, 'management fee rate should be cleared');
    assertEq(cdoEpoch.unclaimedFees(), 0, 'accrued management fees should be waived');
    assertEq(underlying.balanceOf(idleCDO.feeReceiver()), feeReceiverPre, 'feeReceiver should not be paid on default');
    assertApproxEqAbs(cdoEpoch.getContractValue(), fullRecovery, 1, 'active holders should receive full recovery');
    assertEq(
      IdleCreditVault(address(strategy)).defaultRecoveryPrice(),
      fullRecovery * 1e18 / netBasis,
      'recovery price should use net-of-fee active basis'
    );
  }

  /// @notice Equal net claims recover equal amounts when the active and receipt management-fee
  /// periods coincide and the performance fee is zero.
  function testFinalizeDefaultTreatsActiveAndReceiptManagementFeesEqually() external {
    uint256 amount = 1_000_000 * ONE_SCALE;
    address activeUser = address(0xA11CE);
    address receiptUser = address(0xB0B);

    // Zero buffer removes the intentional buffer-interest difference between active and receipt claims
    // so both lenders have identical pre-fee claims and must recover identically under management fees.
    uint256 duration = cdoEpoch.epochDuration();
    vm.prank(owner);
    cdoEpoch.setEpochParams(duration, 0);
    _setFeeParams(cdoEpoch.feeReceiver(), 0, cdoEpoch.feeSplit(), 2_000); // 2% / yr mgmt fee

    deal(defaultUnderlying, activeUser, amount);
    deal(defaultUnderlying, receiptUser, amount);

    vm.startPrank(activeUser);
    underlying.approve(address(idleCDO), amount);
    idleCDO.depositAA(amount);
    vm.stopPrank();

    vm.startPrank(receiptUser);
    underlying.approve(address(idleCDO), amount);
    idleCDO.depositAA(amount);
    vm.stopPrank();

    // Receipt user requests full withdrawal before epoch start (paying upfront management fee
    // for epochDuration).
    vm.prank(receiptUser);
    cdoEpoch.requestWithdraw(0, address(AAtranche));

    // Start epoch immediately and default at exact epochEndDate (accruing active holder's
    // management fee for the exact same epochDuration paid upfront by the receipt holder).
    vm.prank(manager);
    cdoEpoch.startEpoch();
    deal(defaultUnderlying, borrower, 0);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);
    _checkDefault();

    uint256 recovered = amount; // 50% principal recovery
    uint256 feeReceiverPre = underlying.balanceOf(idleCDO.feeReceiver());
    deal(defaultUnderlying, manager, recovered);
    vm.startPrank(manager);
    underlying.approve(address(strategy), recovered);
    cdoEpoch.finalizeDefault(recovered, manager);
    vm.stopPrank();

    // Receipt user claims defaulted receipt.
    uint256 receiptBalPre = underlying.balanceOf(receiptUser);
    vm.prank(receiptUser);
    cdoEpoch.claimWithdrawRequest();
    uint256 receiptRecovered = underlying.balanceOf(receiptUser) - receiptBalPre;

    // Active user requests and claims post-default withdrawal.
    uint256 activeBalPre = underlying.balanceOf(activeUser);
    vm.startPrank(activeUser);
    cdoEpoch.requestWithdraw(0, address(AAtranche));
    cdoEpoch.claimWithdrawRequest();
    vm.stopPrank();
    uint256 activeRecovered = underlying.balanceOf(activeUser) - activeBalPre;

    assertEq(underlying.balanceOf(idleCDO.feeReceiver()), feeReceiverPre, 'feeReceiver should get nothing');
    // Both lenders deposited identical amounts and held through the same period, so they recover equally.
    assertApproxEqAbs(activeRecovered, receiptRecovered, 2, 'active and receipt holders should recover equally');
    assertApproxEqAbs(activeRecovered + receiptRecovered, recovered, 4, 'lenders should receive full recovery');
  }

  function _checkDefault() internal view {
    assertEq(cdoEpoch.defaulted(), true, 'pool is not defaulted');
    assertEq(cdoEpoch.allowAAWithdrawRequest(), false, 'allowAAWithdrawRequest is wrong');
    assertEq(cdoEpoch.allowBBWithdrawRequest(), false, 'allowBBWithdrawRequest is wrong');
    assertEq(cdoEpoch.paused(), true, 'cdo is not paused');
  }

  function testOnlyCDOCanGetFundsFromBorrower() external {
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(address(222));
    cdoEpoch.getFundsFromBorrower(3);

    deal(defaultUnderlying, borrower, 1000);

    // cdo can call this
    vm.prank(address(idleCDO));
    cdoEpoch.getFundsFromBorrower(3);
  }

  function testGetInstantWithdrawFunds() external {
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(address(222));
    cdoEpoch.getInstantWithdrawFunds();

    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);
    
    // start epoch
    _startEpochAndCheckPrices(0);
    // end epoch with gain and decreased apy
    _toggleEpoch(false, initialProvidedApr / 2, _expectedFundsEndEpoch());
    // request instant withdraw
    cdoEpoch.requestWithdraw(0, address(AAtranche));

    // owner or manager cannot get funds if epoch is not running
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.getInstantWithdrawFunds();

    // start new epoch
    _startEpochAndCheckPrices(0);

    // owner or manager cannot get funds before deadline
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.getInstantWithdrawFunds();

    uint256 balStrategyPre = IERC20Detailed(defaultUnderlying).balanceOf(address(strategy));
    uint256 instantFunds = IdleCreditVault(address(strategy)).pendingInstantWithdraws();
    // skip to instant withdraw deadline
    vm.warp(block.timestamp + cdoEpoch.instantWithdrawDelay() + 1);
    // get pending instant withdraw funds from borrower
    _getInstantFunds();

    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(address(strategy)) - balStrategyPre, instantFunds, 'strategy got wrong amount of funds');
    assertEq(cdoEpoch.allowInstantWithdraw(), true, 'allowInstantWithdraw is wrong');
    assertEq(IdleCreditVault(address(strategy)).pendingInstantWithdraws(), 0, 'pendingInstantWithdraws is wrong');
  }

  function testGetInstantWithdrawFundsDefault() external {
    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);
    
    // start epoch
    _startEpochAndCheckPrices(0);
    // end epoch with gain and decreased apy
    _toggleEpoch(false, initialProvidedApr / 2, _expectedFundsEndEpoch());
    // request instant withdraw
    cdoEpoch.requestWithdraw(0, address(AAtranche));

    // start new epoch
    _startEpochAndCheckPrices(0);
    // skip to instant withdraw deadline
    vm.warp(block.timestamp + cdoEpoch.instantWithdrawDelay() + 1);

    // assert that there are pending instant withdraw
    assertEq(IdleCreditVault(address(strategy)).pendingInstantWithdraws() > 0, true, 'pendingInstantWithdraws is wrong');

    // we don't deal funds to borrower so the pool will default and try to get funds
    vm.prank(manager);
    cdoEpoch.getInstantWithdrawFunds();

    _checkDefault();
  }

  function testRequestWithdrawNormal() external {
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    uint256 amountWei = 10000 * ONE_SCALE;

    // AARatio 50%
    uint256 mintedAA = idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);
    _transferBurnedTrancheTokens(address(this), true);
    _transferBurnedTrancheTokens(address(this), false);

    // start epoch
    _startEpochAndCheckPrices(0);
    // stop epoch
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    // request normal withdraw, but with amount too high
    uint256 trancheReqAA = IERC20Detailed(address(AAtranche)).balanceOf(address(this)) + 1;
    vm.expectRevert();
    cdoEpoch.requestWithdraw(trancheReqAA, address(AAtranche));
    uint256 trancheReqBB = IERC20Detailed(address(BBtranche)).balanceOf(address(this)) + 1;
    vm.expectRevert();
    cdoEpoch.requestWithdraw(trancheReqBB, address(BBtranche));

    IdleCreditVault _strategy = IdleCreditVault(address(strategy));
    uint256 maxAA = cdoEpoch.maxWithdrawable(address(this), idleCDO.AATranche());
    uint256 lastNAVAA = cdoEpoch.lastNAVAA();
    (uint256 netInterest, ) = _calcInterestForTranche(address(AAtranche), mintedAA / 2);

    // request max withdraw (returned value is amount + net interest for next epoch)
    uint256 strategyTokenBalUser = IERC20Detailed(strategyToken).balanceOf(address(this));
    uint256 strategyTokenBalCDO = IERC20Detailed(strategyToken).balanceOf(address(cdoEpoch));
    uint256 requestedAA1 = cdoEpoch.requestWithdraw(mintedAA / 2, address(AAtranche));

    assertEq(
      IERC20Detailed(address(strategy)).balanceOf(address(this)) - strategyTokenBalUser,
      requestedAA1,
      'strategyTokens for user not minted properly on first request'
    );
    assertEq(
      strategyTokenBalCDO - IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch)),
      requestedAA1 - netInterest,
      'strategyTokens for cdo not burned properly on first request'
    );
    assertEq(IERC20Detailed(address(AAtranche)).balanceOf(address(this)), mintedAA / 2, 'AA tranches not burned after first request');
    assertApproxEqAbs(requestedAA1, maxAA / 2, 1, 'first requested amount for AA is wrong');
    assertEq(lastNAVAA - cdoEpoch.lastNAVAA(), requestedAA1 - netInterest, 'lastNAVAA is wrong after first request');

    // between first and second request the AA tranche apr split ratio changes so we need to refetch it
    maxAA = cdoEpoch.maxWithdrawable(address(this), idleCDO.AATranche());
    strategyTokenBalUser = IERC20Detailed(strategyToken).balanceOf(address(this));
    strategyTokenBalCDO = IERC20Detailed(strategyToken).balanceOf(address(cdoEpoch));
    lastNAVAA = cdoEpoch.lastNAVAA();

    uint256 requestedAA2 = cdoEpoch.requestWithdraw(0, address(AAtranche));

    assertEq(requestedAA2, maxAA, 'first requested amount for AA is wrong');
    // approximated because of different decimals between tranche token and underlying
    assertApproxEqAbs(cdoEpoch.lastNAVAA(), 0, 10000, 'lastNAVAA should be 0');
    assertEq(IERC20Detailed(address(AAtranche)).balanceOf(address(this)), 0, 'AA tranches not burned');
    assertEq(
      IERC20Detailed(address(strategy)).balanceOf(address(this)) - strategyTokenBalUser,
      requestedAA2,
      'strategyTokens for user not minted properly on second request'
    );
    assertEq(
      strategyTokenBalCDO - IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch)),
      lastNAVAA - cdoEpoch.lastNAVAA(),
      'strategyTokens for cdo not burned properly on second request'
    );
    assertEq(_strategy.pendingWithdraws(), requestedAA1 + requestedAA2, 'pendingWithdraws for AA is wrong');
    assertEq(_strategy.withdrawsRequests(address(this)), requestedAA1 + requestedAA2, 'withdrawsRequests for AA is wrong');

    strategyTokenBalUser = IERC20Detailed(strategyToken).balanceOf(address(this));
    strategyTokenBalCDO = IERC20Detailed(strategyToken).balanceOf(address(cdoEpoch));
    uint256 lastNAVBB = cdoEpoch.lastNAVBB();
    uint256 maxBB = cdoEpoch.maxWithdrawable(address(this), idleCDO.BBTranche());
    uint256 requestedBB = cdoEpoch.requestWithdraw(0, address(BBtranche));
    // approximated because of different decimals between tranche token and underlying
    assertApproxEqAbs(cdoEpoch.lastNAVBB(), 0, 10000, 'lastNAVBB should be 0');
    assertEq(IERC20Detailed(address(BBtranche)).balanceOf(address(this)), 0, 'AA tranches not burned');
    assertEq(
      IERC20Detailed(strategyToken).balanceOf(address(this)) - strategyTokenBalUser, requestedBB, 'strategyTokens for user not minted properly on BB request'
    );
    assertEq(
      strategyTokenBalCDO - IERC20Detailed(strategyToken).balanceOf(address(cdoEpoch)),
      lastNAVBB - cdoEpoch.lastNAVBB(),
      'strategyTokens for cdo not burned properly on BB request'
    );
    assertEq(_strategy.pendingWithdraws(), requestedAA1 + requestedAA2 + requestedBB, 'pendingWithdraws for BB request is wrong');
    assertEq(_strategy.withdrawsRequests(address(this)), requestedAA1 + requestedAA2 + requestedBB, 'withdrawsRequests for BB is wrong');
    assertEq(maxBB > 0, true, 'maxBB is wrong');
    assertEq(requestedBB, maxBB, 'requested amount for BB is wrong');
  }

  function testRequestWithdrawNormalWithPrevRequests() external {
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    // deposit 10000 with this contract
    uint256 amountWei = 10000 * ONE_SCALE;
    uint256 mintedAA = idleCDO.depositAA(amountWei);
    // deposit 10000 with user1
    address user1 = makeAddr('user1');
    _depositWithUser(user1, amountWei, true);

    // we request a withdraw right after deposit for user1 for the whole amount + interest of next epoch
    vm.startPrank(user1);
    cdoEpoch.requestWithdraw(0, address(AAtranche));
    vm.stopPrank();

    // start epoch
    _startEpochAndCheckPrices(0);
    // stop epoch
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    // we now request a withdraw for address(this) for half of the funds
    cdoEpoch.requestWithdraw(mintedAA / 2, address(AAtranche));
    // and now we try to claim directly right after, trying 
    // to take funds that were reserved for user1 without waiting for the epoch
    vm.expectRevert();
    cdoEpoch.claimWithdrawRequest();

    // now claim with user1
    vm.startPrank(user1);
    cdoEpoch.claimWithdrawRequest();
    vm.stopPrank();

    // start epoch
    _startEpochAndCheckPrices(1);
    // stop epoch
    _stopEpochAndCheckPrices(1, initialProvidedApr, _expectedFundsEndEpoch());

    // after an epoch the user can claim
    cdoEpoch.claimWithdrawRequest();
  }

  function testApr0WithdrawGetsInterestAtStopEpoch() external {
    // Scenario: APR is 0 at request time and stopEpoch receives a positive override interest.
    // Expectation: requester receives principal + pro-rata APR0 interest on claim.
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);

    uint256 amount = 10000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    // start epoch 0
    _startEpochAndCheckPrices(0);

    // stop epoch 0 and set next apr to 0
    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    deal(defaultUnderlying, borrower, expectedInterest);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    _forceLastEpochAprToZero();

    // request withdraw while apr is 0 (principal only)
    uint256 trancheBal = IERC20(AAtranche).balanceOf(address(this));
    uint256 trancheReq = trancheBal / 2;
    uint256 principal = cdoEpoch.requestWithdraw(trancheReq, address(AAtranche));
    uint256 poolPrincipal = cdoEpoch.getContractValue();

    // start epoch 1 (apr still 0)
    _startEpochAndCheckPrices(1);

    // stop epoch 1 with override interest (pool interest)
    uint256 poolInterest = 100 * ONE_SCALE;
    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 pendingWithdraws = IdleCreditVault(address(strategy)).pendingWithdraws();
    deal(defaultUnderlying, borrower, poolInterest + pendingWithdraws + amount);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, poolInterest);

    uint256 balBefore = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    uint256 balAfter = underlying.balanceOf(address(this));

    uint256 totalPrincipal = poolPrincipal + principal;
    uint256 expectedWithdrawInterest = totalPrincipal == 0 ? 0 : poolInterest * principal / totalPrincipal;
    assertApproxEqAbs(balAfter - balBefore, principal + expectedWithdrawInterest, 5, "apr0 withdraw interest wrong");
  }

  function testApr0WithdrawGetsNetInterestAtStopEpochWithFees() external {
    // Scenario: same as above but with protocol fees enabled.
    // Expectation: requester receives principal + pro-rata APR0 interest net of fees.
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);

    uint256 amount = 10000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    deal(defaultUnderlying, borrower, expectedInterest);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    _forceLastEpochAprToZero();

    uint256 trancheReq = IERC20(AAtranche).balanceOf(address(this)) / 2;
    uint256 principal = cdoEpoch.requestWithdraw(trancheReq, address(AAtranche));
    uint256 poolPrincipal = cdoEpoch.getContractValue();

    _startEpochAndCheckPrices(1);

    uint256 poolInterest = 100 * ONE_SCALE;
    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 pendingWithdraws = IdleCreditVault(address(strategy)).pendingWithdraws();
    deal(defaultUnderlying, borrower, poolInterest + pendingWithdraws + amount);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, poolInterest);

    uint256 balBefore = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    uint256 balAfter = underlying.balanceOf(address(this));

    uint256 expectedWithdrawInterest = _calcApr0NetForPrincipal(poolInterest, poolPrincipal, principal, principal, cdoEpoch.fee());
    assertApproxEqAbs(balAfter - balBefore, principal + expectedWithdrawInterest, 5, 'apr0 net withdraw interest wrong');
  }

  function testApr0WithdrawMultiUserProRataSameEpoch() external {
    // Scenario: two AA users request APR0 withdraws in the same epoch, then withdraw remaining balances.
    // Expectation: each claim is pro-rata by APR0 principal and total gains match 2:1 deposit ratio.
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);

    address user1 = makeAddr("apr0-user1");
    uint256 amountThis = 10000 * ONE_SCALE;
    uint256 amountUser1 = 5000 * ONE_SCALE;

    idleCDO.depositAA(amountThis);
    _transferBurnedTrancheTokens(address(this), true);
    _depositWithUser(user1, amountUser1, true);

    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    deal(defaultUnderlying, borrower, expectedInterest);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    _forceLastEpochAprToZero();
    uint256 balThisStart = underlying.balanceOf(address(this));
    uint256 balUser1Start = underlying.balanceOf(user1);

    {
      uint256 principalThis;
      uint256 principalUser1;
      uint256 expectedThisInterest;
      uint256 expectedUser1Interest;
      {
        principalThis = cdoEpoch.requestWithdraw(IERC20(AAtranche).balanceOf(address(this)) / 2, address(AAtranche));
        uint256 user1AABal = IERC20(AAtranche).balanceOf(user1);
        vm.prank(user1);
        principalUser1 = cdoEpoch.requestWithdraw(user1AABal / 2, address(AAtranche));

        uint256 poolPrincipal = cdoEpoch.getContractValue();
        uint256 apr0Principal = principalThis + principalUser1;

        expectedThisInterest = _calcApr0NetForPrincipal(150 * ONE_SCALE, poolPrincipal, apr0Principal, principalThis, cdoEpoch.fee());
        expectedUser1Interest = _calcApr0NetForPrincipal(150 * ONE_SCALE, poolPrincipal, apr0Principal, principalUser1, cdoEpoch.fee());
      }

      _startEpochAndCheckPrices(1);

      {
        uint256 poolInterest = 150 * ONE_SCALE;
        vm.warp(cdoEpoch.epochEndDate() + 1);
        uint256 pendingWithdraws = IdleCreditVault(address(strategy)).pendingWithdraws();
        deal(defaultUnderlying, borrower, poolInterest + pendingWithdraws + amountThis + amountUser1);
        vm.prank(manager);
        cdoEpoch.stopEpoch(0, poolInterest);
      }

      {
        uint256 balThisPre = underlying.balanceOf(address(this));
        cdoEpoch.claimWithdrawRequest();
        uint256 balThisPost = underlying.balanceOf(address(this));
        assertApproxEqAbs(balThisPost - balThisPre, principalThis + expectedThisInterest, 5, 'apr0 pro-rata wrong for user this');
      }

      {
        uint256 balUser1Pre = underlying.balanceOf(user1);
        vm.prank(user1);
        cdoEpoch.claimWithdrawRequest();
        uint256 balUser1Post = underlying.balanceOf(user1);
        assertApproxEqAbs(balUser1Post - balUser1Pre, principalUser1 + expectedUser1Interest, 5, 'apr0 pro-rata wrong for user1');
      }
    }

    // request and claim the remaining balances so both users fully exit
    _runApr0RemainingWithdrawRound(user1, 2, 60 * ONE_SCALE, amountThis + amountUser1);

    uint256 totalClaimThis = underlying.balanceOf(address(this)) - balThisStart;
    uint256 totalClaimUser1 = underlying.balanceOf(user1) - balUser1Start;
    assertApproxEqAbs(totalClaimThis - amountThis, 140 * ONE_SCALE, 2, "total gain wrong for user this");
    assertApproxEqAbs(totalClaimUser1 - amountUser1, 70 * ONE_SCALE, 2, "total gain wrong for user1");

    assertEq(IERC20(AAtranche).balanceOf(address(this)), 0, "user this should have no AA left");
    assertEq(IERC20(AAtranche).balanceOf(user1), 0, "user1 should have no AA left");
  }

  function testApr0WithdrawMixedAABBProRata() external {
    // Scenario: one AA user and one BB user both request APR0 withdraws in the same epoch.
    // Expectation: each claim amount matches principal + expected APR0 interest for that principal.
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);

    address userBB = makeAddr("apr0-user-bb");
    uint256 amountAA = 10000 * ONE_SCALE;
    uint256 amountBB = 10000 * ONE_SCALE;

    idleCDO.depositAA(amountAA);
    _transferBurnedTrancheTokens(address(this), true);
    _depositWithUser(userBB, amountBB, false);

    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    deal(defaultUnderlying, borrower, expectedInterest);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    _forceLastEpochAprToZero();

    uint256 principalAA;
    uint256 principalBB;
    uint256 expectedAAInterest;
    uint256 expectedBBInterest;
    {
      principalAA = cdoEpoch.requestWithdraw(IERC20(AAtranche).balanceOf(address(this)) / 2, address(AAtranche));
      uint256 userBBBBBal = IERC20(BBtranche).balanceOf(userBB);
      vm.prank(userBB);
      principalBB = cdoEpoch.requestWithdraw(userBBBBBal / 2, address(BBtranche));

      uint256 poolPrincipal = cdoEpoch.getContractValue();
      uint256 apr0Principal = principalAA + principalBB;
      expectedAAInterest = _calcApr0NetForPrincipal(90 * ONE_SCALE, poolPrincipal, apr0Principal, principalAA, cdoEpoch.fee());
      expectedBBInterest = _calcApr0NetForPrincipal(90 * ONE_SCALE, poolPrincipal, apr0Principal, principalBB, cdoEpoch.fee());
    }

    _startEpochAndCheckPrices(1);

    uint256 poolInterest = 90 * ONE_SCALE;
    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 pendingWithdraws = IdleCreditVault(address(strategy)).pendingWithdraws();
    deal(defaultUnderlying, borrower, poolInterest + pendingWithdraws + amountAA + amountBB);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, poolInterest);

    uint256 balAAPre = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    uint256 balAAPost = underlying.balanceOf(address(this));
    assertApproxEqAbs(balAAPost - balAAPre, principalAA + expectedAAInterest, 5, "apr0 AA claim wrong");

    uint256 balBBPre = underlying.balanceOf(userBB);
    vm.prank(userBB);
    cdoEpoch.claimWithdrawRequest();
    uint256 balBBPost = underlying.balanceOf(userBB);
    assertApproxEqAbs(balBBPost - balBBPre, principalBB + expectedBBInterest, 5, "apr0 BB claim wrong");

    assertApproxEqAbs(balAAPost - balAAPre, balBBPost - balBBPre, 1, "Interest is different between AA and BB");
  }

  function testApr0WithdrawNoOverrideInterestGetsNoApr0Interest() external {
    // Scenario: APR0 withdraw exists but next stopEpoch has no override interest (_interest == 0).
    // Expectation: apr0RateByEpoch stays 0 and claim pays principal only.
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);

    uint256 amount = 10000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    deal(defaultUnderlying, borrower, expectedInterest);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    _forceLastEpochAprToZero();

    uint256 reqEpoch = IdleCreditVault(address(strategy)).epochNumber();
    uint256 principal = cdoEpoch.requestWithdraw(IERC20(AAtranche).balanceOf(address(this)) / 2, address(AAtranche));

    _startEpochAndCheckPrices(1);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 pendingWithdraws = IdleCreditVault(address(strategy)).pendingWithdraws();
    deal(defaultUnderlying, borrower, pendingWithdraws + amount);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    assertEq(IdleCreditVault(address(strategy)).apr0RateByEpoch(reqEpoch), 0, "apr0 rate should be 0");

    uint256 balBefore = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    uint256 balAfter = underlying.balanceOf(address(this));
    assertApproxEqAbs(balAfter - balBefore, principal, 1, "apr0 claim should be principal only");
  }

  function testApr0WithdrawNoOverrideInterestWhenClosingPool() external {
    // Scenario: APR0 withdraw exists and pool is closed with sentinel (_interest == 1).
    // Expectation: APR0 rate is not set and claim remains principal-only.
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);

    uint256 amount = 10000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    deal(defaultUnderlying, borrower, expectedInterest);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    _forceLastEpochAprToZero();

    uint256 reqEpoch = IdleCreditVault(address(strategy)).epochNumber();
    uint256 principal = cdoEpoch.requestWithdraw(IERC20(AAtranche).balanceOf(address(this)) / 2, address(AAtranche));

    _startEpochAndCheckPrices(1);

    uint256 totFunds = _expectedFundsEndEpoch() + cdoEpoch.getContractValue();
    vm.warp(cdoEpoch.epochEndDate() + 1);
    deal(defaultUnderlying, borrower, totFunds);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 1);

    assertEq(IdleCreditVault(address(strategy)).apr0RateByEpoch(reqEpoch), 0, "apr0 rate should stay 0");

    uint256 balBefore = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    uint256 balAfter = underlying.balanceOf(address(this));
    assertApproxEqAbs(balAfter - balBefore, principal, 1, "apr0 close pool claim should be principal only");
  }

  /// @notice Both APR setters preserve open APR-zero receipts until a normal stop can apply the next rate.
  function testApr0ReceiptsSettleBeforeSwitchToFixedApr() external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    uint256 duration = cdoEpoch.epochDuration();
    uint256 buffer = cdoEpoch.bufferPeriod();
    vm.prank(manager);
    cv.setAprs(0, 0);
    uint256 shares = idleCDO.depositAA(10_000 * ONE_SCALE);
    uint256 receipt = cdoEpoch.requestWithdraw(shares / 2, address(AAtranche));
    assertGt(receipt, 0);
    assertEq(cv.apr0TotalPrincipal(), receipt);

    vm.startPrank(manager);
    vm.expectRevert(NotAllowed.selector);
    cv.setAprs(initialProvidedApr, initialProvidedApr);
    vm.expectRevert(NotAllowed.selector);
    cv.setAprsWithBuffer(initialProvidedApr, duration, buffer);
    cv.setAprsWithBuffer(0, duration, buffer);
    vm.stopPrank();
    assertEq(cv.unscaledApr(), 0);
    assertEq(cv.getApr(), 0);

    _startEpochAndCheckPrices(0);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);
    assertFalse(cdoEpoch.defaulted());
    assertEq(cv.apr0TotalPrincipal(), 0);
    assertEq(cv.unscaledApr(), initialProvidedApr);
    uint256 balanceBefore = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    assertEq(underlying.balanceOf(address(this)) - balanceBefore, receipt);
  }

  function testApr0WithdrawRollsAcrossEpochsNoDoubleAccrual() external {
    // Scenario: same user makes APR0 requests in different epochs before claiming.
    // Expectation: each request accrues exactly once for its own epoch (no double accrual).
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);

    uint256 amount = 10000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    deal(defaultUnderlying, borrower, expectedInterest);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    _forceLastEpochAprToZero();

    uint256 principal1;
    uint256 principal2;
    uint256 expectedClaim;
    {
      principal1 = cdoEpoch.requestWithdraw(IERC20(AAtranche).balanceOf(address(this)) / 3, address(AAtranche));
      uint256 poolPrincipal1 = cdoEpoch.getContractValue();

      _startEpochAndCheckPrices(1);

      uint256 poolInterest1 = 90 * ONE_SCALE;
      vm.warp(cdoEpoch.epochEndDate() + 1);
      uint256 pendingWithdraws1 = IdleCreditVault(address(strategy)).pendingWithdraws();
      deal(defaultUnderlying, borrower, poolInterest1 + pendingWithdraws1 + amount);
      vm.prank(manager);
      cdoEpoch.stopEpoch(0, poolInterest1);
      expectedClaim = principal1 + _calcApr0NetForPrincipal(poolInterest1, poolPrincipal1, principal1, principal1, cdoEpoch.fee());
    }
    {
      principal2 = cdoEpoch.requestWithdraw(IERC20(AAtranche).balanceOf(address(this)) / 4, address(AAtranche));
      uint256 poolPrincipal2 = cdoEpoch.getContractValue();

      _startEpochAndCheckPrices(2);

      uint256 poolInterest2 = 70 * ONE_SCALE;
      vm.warp(cdoEpoch.epochEndDate() + 1);
      uint256 pendingWithdraws2 = IdleCreditVault(address(strategy)).pendingWithdraws();
      deal(defaultUnderlying, borrower, poolInterest2 + pendingWithdraws2 + amount);
      vm.prank(manager);
      cdoEpoch.stopEpoch(0, poolInterest2);
      expectedClaim += principal2 + _calcApr0NetForPrincipal(poolInterest2, poolPrincipal2, principal2, principal2, cdoEpoch.fee());
    }

    uint256 balBefore = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    uint256 balAfter = underlying.balanceOf(address(this));
    assertApproxEqAbs(balAfter - balBefore, expectedClaim, 8, 'apr0 rolling claim wrong');
  }

  function testApr0WithdrawLateClaimDoesNotAccrueExtraEpochs() external {
    // Scenario: user delays claiming across multiple subsequent epochs.
    // Expectation: claim amount is fixed by the original APR0 settlement epoch only.
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);

    uint256 amount = 10000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);

    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    deal(defaultUnderlying, borrower, expectedInterest);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);

    _forceLastEpochAprToZero();

    uint256 principal = cdoEpoch.requestWithdraw(IERC20(AAtranche).balanceOf(address(this)) / 2, address(AAtranche));
    uint256 poolPrincipal = cdoEpoch.getContractValue();

    _startEpochAndCheckPrices(1);

    uint256 poolInterest1 = 100 * ONE_SCALE;
    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 pendingWithdraws = IdleCreditVault(address(strategy)).pendingWithdraws();
    deal(defaultUnderlying, borrower, poolInterest1 + pendingWithdraws + amount);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, poolInterest1);

    uint256 expectedClaim = principal + _calcApr0NetForPrincipal(poolInterest1, poolPrincipal, principal, principal, cdoEpoch.fee());

    _startEpochAndCheckPrices(2);
    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 poolInterest2 = 50 * ONE_SCALE;
    deal(defaultUnderlying, borrower, poolInterest2 + amount);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, poolInterest2);

    _startEpochAndCheckPrices(3);
    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 poolInterest3 = 30 * ONE_SCALE;
    deal(defaultUnderlying, borrower, poolInterest3 + amount);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, poolInterest3);

    uint256 balBefore = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    uint256 balAfter = underlying.balanceOf(address(this));
    assertApproxEqAbs(balAfter - balBefore, expectedClaim, 5, "apr0 late claim changed");
  }

  function _runApr0RemainingWithdrawRound(address user1, uint256 epochToStart, uint256 poolInterest, uint256 fundingBuffer) internal {
    // Helper used by multi-user APR0 test: withdraw full remaining balances and validate both claims.
    uint256 principalThis = cdoEpoch.requestWithdraw(0, address(AAtranche));
    vm.prank(user1);
    uint256 principalUser1 = cdoEpoch.requestWithdraw(0, address(AAtranche));
    uint256 poolPrincipal = cdoEpoch.getContractValue();

    _startEpochAndCheckPrices(epochToStart);
    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 pendingWithdraws = IdleCreditVault(address(strategy)).pendingWithdraws();
    deal(defaultUnderlying, borrower, poolInterest + pendingWithdraws + fundingBuffer);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, poolInterest);

    uint256 balThisPre = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    assertApproxEqAbs(
      underlying.balanceOf(address(this)) - balThisPre,
      principalThis + _calcApr0NetForPrincipal(poolInterest, poolPrincipal, principalThis + principalUser1, principalThis, cdoEpoch.fee()),
      5,
      "apr0 second claim wrong for user this"
    );

    uint256 balUser1Pre = underlying.balanceOf(user1);
    vm.prank(user1);
    cdoEpoch.claimWithdrawRequest();
    assertApproxEqAbs(
      underlying.balanceOf(user1) - balUser1Pre,
      principalUser1 + _calcApr0NetForPrincipal(poolInterest, poolPrincipal, principalThis + principalUser1, principalUser1, cdoEpoch.fee()),
      5,
      "apr0 second claim wrong for user1"
    );
  }

  function _forceLastEpochAprToZero() internal {
    stdstore.target(address(cdoEpoch)).sig(cdoEpoch.lastEpochApr.selector).checked_write(uint256(0));
  }

  function _calcApr0NetForPrincipal(uint256 interest, uint256 poolPrincipal, uint256 apr0Principal, uint256 principal, uint256 feeBps)
    internal
    pure
    returns (uint256)
  {
    uint256 totalPrincipal = poolPrincipal + apr0Principal;
    if (totalPrincipal == 0 || principal == 0) {
      return 0;
    }
    uint256 gross = interest * principal / totalPrincipal;
    uint256 fees = gross * feeBps / FULL_ALLOC;
    return gross - fees;
  }

  function _expectedLossAdjustedClaim(
    uint256 activeNav,
    uint256 expectedInterest,
    uint256 pendingFees,
    uint256 feeBps,
    uint256 savedNAV,
    uint256 pendingBasis,
    uint256 lossAmount
  ) internal pure returns (uint256 claimAmount) {
    uint256 activeInterest = expectedInterest > pendingFees ? expectedInterest - pendingFees : 0;
    uint256 activeBasis = activeNav + activeInterest;
    if (activeBasis > savedNAV) {
      activeBasis -= (activeBasis - savedNAV) * feeBps / FULL_ALLOC;
    }
    uint256 pendingLoss = lossAmount * pendingBasis / (activeBasis + pendingBasis);
    claimAmount = pendingBasis - pendingLoss;
  }

  function _expectedApr0LossClaims(uint256 interest, uint256 poolPrincipal, uint256 principalA, uint256 principalB, uint256 feeBps, uint256 lossAmount)
    internal
    pure
    returns (uint256 claimA, uint256 claimB)
  {
    uint256 apr0Principal = principalA + principalB;
    uint256 interestA = _calcApr0NetForPrincipal(interest, poolPrincipal, apr0Principal, principalA, feeBps);
    uint256 interestB = _calcApr0NetForPrincipal(interest, poolPrincipal, apr0Principal, principalB, feeBps);
    uint256 totalPendingBasis = principalA + interestA + principalB + interestB;
    uint256 activeBasis = poolPrincipal + interest - interestA - interestB;
    uint256 pendingLoss = lossAmount * totalPendingBasis / (activeBasis + totalPendingBasis);
    uint256 pendingRecoveryPrice = (totalPendingBasis - pendingLoss) * ONE_TRANCHE / totalPendingBasis;
    claimA = (principalA + interestA) * pendingRecoveryPrice / ONE_TRANCHE;
    claimB = (principalB + interestB) * pendingRecoveryPrice / ONE_TRANCHE;
  }

  function _calcApr0StopEpochVals(uint256 interest, uint256 poolPrincipal, uint256 apr0Principal, uint256 feeBps) internal pure returns (Apr0Calc memory out) {
    uint256 totalPrincipal = poolPrincipal + apr0Principal;
    // calc the share of the interest reserved for apr0
    uint256 apr0Gross = totalPrincipal == 0 ? 0 : interest * apr0Principal / totalPrincipal;
    uint256 apr0Fee = apr0Gross * feeBps / FULL_ALLOC;
    out.apr0Net = apr0Gross - apr0Fee;
    out.poolGross = interest - apr0Gross;
    uint256 poolFee = out.poolGross * feeBps / FULL_ALLOC;
    out.totalFees = poolFee + apr0Fee;
    out.netInterest = out.poolGross - poolFee;
  }

  function _calcInterest(uint256 _amount) internal view returns (uint256) {
    return _calcInterestAtApr(_amount, IdleCreditVault(address(strategy)).getApr());
  }

  function _calcInterestAtApr(uint256 _amount, uint256 _apr) internal view returns (uint256) {
    return _amount * (_apr / 100) * cdoEpoch.epochDuration() / (365 days * ONE_TRANCHE_TOKEN);
  }

  function _calcInterestWithdrawRequest(uint256 _amount, address _tranche) internal view returns (uint256) {
    uint256 _duration = cdoEpoch.epochDuration();
    if (_duration == 0) {
      return 0;
    }

    // calculate total vault interest (they don't get the interest for the buffer period),
    uint256 tvl = cdoEpoch.getContractValue();
    uint256 totInterest = _calcInterest(tvl) * _duration / (_duration + cdoEpoch.bufferPeriod());
    // calculate total tranche interest
    uint256 _trancheAprRatio = _tranche == address(AAtranche) ? cdoEpoch.trancheAPRSplitRatio() : FULL_ALLOC - cdoEpoch.trancheAPRSplitRatio();
    uint256 _instantBalance = _tranche == address(AAtranche) ? cdoEpoch.lastNAVAA() : cdoEpoch.lastNAVBB();
    uint256 totTrancheinterest = totInterest * _trancheAprRatio / FULL_ALLOC;
    // calculate interest for the given tranche and given amount
    return _instantBalance == 0 ? 0 : _amount * totTrancheinterest / _instantBalance;
  }

  function _expectedPriceFromNav(uint256 navPre, uint256 supplyPre, uint256 netInterest, uint256 aaShare) internal view returns (uint256) {
    if (supplyPre == 0) {
      return 0;
    }
    // net interest - net interest for BB
    uint256 netInterestAA = netInterest - (netInterest * (FULL_ALLOC - aaShare) / FULL_ALLOC);
    return (navPre + netInterestAA) * ONE_TRANCHE_TOKEN / supplyPre;
  }

  /// @notice Value shares from the saved net tranche assets without rounding a per-share price first.
  function _navForShares(address tranche, uint256 shares) internal view returns (uint256) {
    if (shares == 0) return 0;
    uint256 nav = tranche == address(AAtranche) ? cdoEpoch.lastNAVAA() : cdoEpoch.lastNAVBB();
    return shares * nav / IERC20(tranche).totalSupply();
  }

  function _calcInterestForTranche(address _tranche, uint256 trancheAmount) internal view returns (uint256, uint256) {
    uint256 interest = _calcInterestWithdrawRequest(_navForShares(_tranche, trancheAmount), _tranche);
    uint256 fees = interest * cdoEpoch.fee() / FULL_ALLOC;
    return (interest - fees, fees);
  }

  // function _calcInterestForTranche(address _tranche, uint256 trancheAmount) internal view returns (uint256, uint256) {
  //   uint256 trancheAPRSplitRatio = cdoEpoch.trancheAPRSplitRatio();
  //   uint256 aprRatio = _tranche == address(AAtranche) ? trancheAPRSplitRatio : FULL_ALLOC - trancheAPRSplitRatio;
  //   uint256 interest = _calcInterestWithdrawRequest(
  //     trancheAmount * cdoEpoch.tranchePrice(_tranche) / ONE_TRANCHE_TOKEN
  //   ) * aprRatio / FULL_ALLOC;
  //   uint256 fees = interest * cdoEpoch.fee() / FULL_ALLOC;
  //   return (interest - fees, fees);
  // }

  function _calcManagementFee(uint256 _nav, uint256 _rate, uint256 _duration) internal pure returns (uint256) {
    return _nav * _rate * _duration / FULL_ALLOC / 365 days;
  }

  function _withdrawRequestManagementFeeDuration() internal view returns (uint256 duration) {
    duration = cdoEpoch.epochDuration();
    if (duration == 0 || cdoEpoch.epochEndDate() == 0) {
      return duration;
    }

    uint256 bufferEnd = cdoEpoch.epochEndDate() + cdoEpoch.bufferPeriod();
    if (block.timestamp < bufferEnd) {
      duration += bufferEnd - block.timestamp;
    }
  }

  function _setManagementFee(uint256 _managementFee) internal {
    _setFeeParams(cdoEpoch.feeReceiver(), cdoEpoch.fee(), cdoEpoch.feeSplit(), _managementFee);
  }

  function _setFeeParams(address _feeReceiver, uint256 _fee, uint256 _feeSplit, uint256 _managementFee) internal {
    // Existing fee-accounting scenarios assume a completed launch epoch.
    if (_managementFee != 0 && IdleCreditVault(address(strategy)).epochNumber() == 0) {
      stdstore.target(address(strategy)).sig(IdleCreditVault(address(strategy)).epochNumber.selector).checked_write(1);
    }
    vm.prank(owner);
    cdoEpoch.setFeeParams(_feeReceiver, _fee, _feeSplit, _managementFee);
  }

  function testRequestWithdrawInstant() external {
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);
    
    // start epoch
    _startEpochAndCheckPrices(0);
    // stop epoch with less apr so instant withdrawal are available
    _stopEpochAndCheckPrices(0, initialProvidedApr - (cdoEpoch.instantWithdrawAprDelta() + 1), _expectedFundsEndEpoch());

    // request instant withdraw, but with amount too high
    uint256 trancheReqAA = IERC20Detailed(address(AAtranche)).balanceOf(address(this)) + 1;
    vm.expectRevert(bytes("ERC20: burn amount exceeds balance"));
    cdoEpoch.requestWithdraw(trancheReqAA, address(AAtranche));
    uint256 trancheReqBB = IERC20Detailed(address(BBtranche)).balanceOf(address(this)) + 1;
    vm.expectRevert(bytes("ERC20: burn amount exceeds balance"));
    cdoEpoch.requestWithdraw(trancheReqBB, address(BBtranche));

    uint256 maxAA = _maxWithdrawableInstant(address(this), idleCDO.AATranche());
    uint256 maxBB = _maxWithdrawableInstant(address(this), idleCDO.BBTranche());

    // request max withdraw
    uint256 strategyTokenBalPre = IERC20Detailed(strategyToken).balanceOf(address(cdoEpoch));
    uint256 strategyTokenUserBalPre = IERC20Detailed(strategyToken).balanceOf(address(this));
    uint256 lastNAVAAPre = cdoEpoch.lastNAVAA();

    uint256 requestedAA = cdoEpoch.requestWithdraw(0, address(AAtranche));

    assertEq(IdleCreditVault(address(strategy)).pendingInstantWithdraws(), requestedAA, 'pendingWithdraws for AA is wrong');
    assertEq(IdleCreditVault(address(strategy)).instantWithdrawsRequests(address(this)), requestedAA, 'withdrawsRequests for AA is wrong');
    assertEq(maxAA > 0, true, 'maxAA is wrong');
    assertEq(requestedAA, maxAA, 'requested amount for AA is wrong');
    assertEq(strategyTokenBalPre - IERC20Detailed(strategyToken).balanceOf(address(cdoEpoch)), requestedAA, 'strategyToken bal is wrong for cdo');
    assertEq(IERC20Detailed(strategyToken).balanceOf(address(this)) - strategyTokenUserBalPre, requestedAA, 'strategyToken bal is wrong for user');
    assertEq(IERC20Detailed(address(AAtranche)).balanceOf(address(this)), 0, 'trancheToken bal is wrong for user');
    assertEq(lastNAVAAPre - cdoEpoch.lastNAVAA(), requestedAA, 'lastNAVAA is wrong');

    uint256 strategyTokenBalPreBB = IERC20Detailed(strategyToken).balanceOf(address(cdoEpoch));
    uint256 strategyTokenUserBalPreBB = IERC20Detailed(strategyToken).balanceOf(address(this));
    uint256 lastNAVBBPre = cdoEpoch.lastNAVBB();

    uint256 requestedBB = cdoEpoch.requestWithdraw(0, address(BBtranche));

    assertEq(IdleCreditVault(address(strategy)).pendingInstantWithdraws(), requestedAA + requestedBB, 'pendingWithdraws for BB is wrong');
    assertEq(IdleCreditVault(address(strategy)).instantWithdrawsRequests(address(this)), requestedAA + requestedBB, 'withdrawsRequests for BB is wrong');
    assertEq(maxBB > 0, true, 'maxBB is wrong');
    assertEq(requestedBB, maxBB, 'requested amount for BB is wrong');
    assertEq(strategyTokenBalPreBB - IERC20Detailed(strategyToken).balanceOf(address(cdoEpoch)), requestedBB, 'strategyToken bal is wrong for cdo');
    assertEq(IERC20Detailed(strategyToken).balanceOf(address(this)) - strategyTokenUserBalPreBB, requestedBB, 'strategyToken bal is wrong for user');
    assertEq(IERC20Detailed(address(BBtranche)).balanceOf(address(this)), 0, 'trancheToken bal is wrong for user');
    assertEq(lastNAVBBPre - cdoEpoch.lastNAVBB(), requestedBB, 'lastNAVBB is wrong');
  }

  function _maxWithdrawableInstant(address _user, address _tranche) internal view returns (uint256) {
    return _navForShares(_tranche, IERC20Detailed(_tranche).balanceOf(_user));
  }
  
  function testClaimWithdrawRequest() external {
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    uint256 mintedAA = idleCDO.depositAA(amountWei);
    uint256 mintedBB = idleCDO.depositBB(amountWei);
    
    // start epoch
    _startEpochAndCheckPrices(0);
    // stop epoch
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    IdleCreditVault _strategy = IdleCreditVault(address(strategy));
    // request withdraw
    uint256 requestedAA1 = cdoEpoch.requestWithdraw(mintedAA / 2, address(AAtranche));

    // do some intermediate deposits to check that everything works even when there are new deposits
    mintedAA = idleCDO.depositAA(amountWei);
    mintedBB = idleCDO.depositBB(amountWei / 2);

    uint256 requestedAA2 = cdoEpoch.requestWithdraw(0, address(AAtranche));
    uint256 requestedBB = cdoEpoch.requestWithdraw(0, address(BBtranche));

    // start epoch
    _startEpochAndCheckPrices(1);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.claimWithdrawRequest();

    // we skip right before the end epoch
    vm.warp(block.timestamp + cdoEpoch.epochDuration() - 1);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.claimWithdrawRequest();

    // stop epoch
    _stopEpochAndCheckPrices(1, initialProvidedApr, _expectedFundsEndEpoch());
    assertEq(_strategy.pendingWithdraws(), 0, 'wrong value of pendingWithdraw');

    uint256 balPre = IERC20Detailed(defaultUnderlying).balanceOf(address(this));
    uint256 strategyTokensPre = IERC20Detailed(strategyToken).balanceOf(address(this));

    cdoEpoch.claimWithdrawRequest();

    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(address(this)) - balPre, requestedAA1 + requestedAA2 + requestedBB, 'claimWithdrawRequest is wrong');
    assertEq(IERC20Detailed(address(AAtranche)).balanceOf(address(this)), 0, 'trancheToken bal is wrong for user');
    assertEq(_strategy.withdrawsRequests(address(this)), 0, 'withdrawsRequests is wrong');
    assertEq(
      strategyTokensPre - IERC20Detailed(strategyToken).balanceOf(address(this)),
      requestedAA1 + requestedAA2 + requestedBB,
      'strategyToken bal is wrong for cdo'
    );
  }

  function testClaimWithdrawRequestEpochRunning() external {
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    uint256 mintedAA = idleCDO.depositAA(amountWei);
    
    // start epoch
    _startEpochAndCheckPrices(0);
    // stop epoch
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    // request withdraw
    uint256 requestedAA1 = cdoEpoch.requestWithdraw(mintedAA / 2, address(AAtranche));

    // start epoch
    _startEpochAndCheckPrices(1);
    // stop epoch
    _stopEpochAndCheckPrices(1, initialProvidedApr, _expectedFundsEndEpoch());

    // start another epoch
    _startEpochAndCheckPrices(2);

    // try to claim while epoch is running
    uint256 balPre = IERC20Detailed(defaultUnderlying).balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();

    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(address(this)) - balPre, requestedAA1, 'claimWithdrawRequest is wrong');
  }

  function testClaimWithdrawRequestWithInstantDefault() external {
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    uint256 mintedAA = idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);
    
    // run epoch 0 till the end
    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    // request normal withdraw
    uint256 requestedAA1 = cdoEpoch.requestWithdraw(mintedAA / 2, address(AAtranche));

    // run epoch 0 till the end, with less apr so instant withdrawal are available
    _startEpochAndCheckPrices(1);
    _stopEpochAndCheckPrices(1, initialProvidedApr / 2, _expectedFundsEndEpoch());

    // request instant withdraw
    cdoEpoch.requestWithdraw(mintedAA / 3, address(AAtranche));

    _startEpochAndCheckPrices(2);
    // skip to instant withdraw deadline
    vm.warp(block.timestamp + cdoEpoch.instantWithdrawDelay() + 1);
    // we don't deal funds to borrower so the pool will default on instant withdraw
    vm.prank(manager);
    cdoEpoch.getInstantWithdrawFunds();

    // stopEpoch will revert as isEpochRunning = false
    vm.prank(manager);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.stopEpoch(initialProvidedApr / 2, 0);

    uint256 balPre = IERC20Detailed(defaultUnderlying).balanceOf(address(this));
    // we try to claim the previous normal withdraw requests which should work
    cdoEpoch.claimWithdrawRequest();

    // user can only claim the first funds back as the second ones were
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(address(this)) - balPre, requestedAA1, 'claimWithdrawRequestAA is wrong');
  }

  function testClaimWithdrawRequestWithDefault() external {
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    uint256 mintedAA = idleCDO.depositAA(amountWei);
    idleCDO.depositBB(amountWei);

    // deposit 10000 with user1
    address user1 = makeAddr('user1');
    _depositWithUser(user1, amountWei, true);
    uint256 balUser1 = underlying.balanceOf(user1);

    // request withdraw right away with user1
    vm.prank(user1);
    cdoEpoch.requestWithdraw(0, address(AAtranche));

    // run epoch 0 till the end
    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    // request normal withdraw with this contract
    cdoEpoch.requestWithdraw(mintedAA / 2, address(AAtranche));

    // run epoch 0 till the end, with same apr but borrower defaults
    _startEpochAndCheckPrices(1);
    _stopEpochAndCheckPrices(1, initialProvidedApr, 0);

    // we try to claim the previous normal withdraw request but new epoch did not roll due to default
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.claimWithdrawRequest();

    // user1 can still withdraw
    vm.prank(user1);
    cdoEpoch.claimWithdrawRequest();
    assertGt(underlying.balanceOf(user1), balUser1, 'User 1 bal did not increase');
  }

  function testClosePoolDefaultStoresResolvedInterestNotSentinel() external {
    uint256 amount = 10_000 * ONE_SCALE;
    idleCDO.depositAA(amount);

    _startEpochAndCheckPrices(0);
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    assertGt(expectedInterest, 1, 'expected interest was not resolved before close');

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 1);

    assertEq(cdoEpoch.defaulted(), true, 'pool should default on close');
    assertEq(cdoEpoch.expectedEpochInterest(), expectedInterest, 'resolved close interest was not persisted');
    assertNotEq(cdoEpoch.expectedEpochInterest(), 1, 'close-pool sentinel counted as interest');
  }

  function testFinalizeDefaultIncludesStartEpochFailedSendReserve() external {
    uint256 amount = 10_000 * ONE_SCALE;
    idleCDO.depositAA(amount);

    uint256 strategyUnderlyingPre = underlying.balanceOf(address(strategy));
    vm.mockCallRevert(
      address(underlying), abi.encodeWithSelector(bytes4(keccak256('transfer(address,uint256)')), borrower, amount), bytes('borrower transfer failed')
    );

    vm.prank(manager);
    cdoEpoch.startEpoch();
    vm.clearMockedCalls();

    _checkDefault();
    assertEq(underlying.balanceOf(address(strategy)), strategyUnderlyingPre, "failed send not kept in strategy");

    vm.prank(owner);
    cdoEpoch.finalizeDefault(0, address(0));

    assertApproxEqAbs(cdoEpoch.getContractValue(), amount, 2, 'returned strategy funds were not included in finalized active NAV');
  }

  /// @notice Zero recovery finalizes the default, exposes a zero price, and clears receipts at zero payout.
  function testFinalizeDefaultWithZeroRecoveryPrice() external {
    address pendingUser = makeAddr('zero-recovery-pending-user');
    _depositWithUser(pendingUser, 10_000 * ONE_SCALE, true);

    uint256 pendingUserShares = AAtranche.balanceOf(pendingUser);
    vm.prank(pendingUser);
    cdoEpoch.requestWithdraw(pendingUserShares / 2, address(AAtranche));

    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, 0);
    _checkDefault();

    vm.prank(owner);
    cdoEpoch.finalizeDefault(0, address(0));

    IdleCreditVault creditVault = IdleCreditVault(address(strategy));
    assertTrue(creditVault.defaultRecoveryFinalized(), 'zero recovery was not finalized');
    assertEq(creditVault.defaultRecoveryPrice(), 0, 'zero recovery stored a nonzero price');
    assertEq(cdoEpoch.virtualPrice(address(AAtranche)), 0, 'active AA price did not expose the full loss');

    uint256 balancePre = underlying.balanceOf(pendingUser);
    vm.prank(pendingUser);
    cdoEpoch.claimWithdrawRequest();
    assertEq(underlying.balanceOf(pendingUser), balancePre, 'zero-price receipt paid underlying');
    assertEq(creditVault.withdrawsRequests(pendingUser), 0, 'zero-price receipt was not cleared');
  }

  /// @notice Positive recovery below 1e18 price precision finalizes and remains isolated as dust.
  function testFinalizeDefaultWithSubprecisionRecoveryPrice() external {
    uint256 amount = 2 * ONE_TRANCHE;
    deal(defaultUnderlying, address(this), amount, true);
    idleCDO.depositAA(amount);

    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, 0);
    _checkDefault();

    deal(defaultUnderlying, manager, 1);
    vm.startPrank(manager);
    underlying.approve(address(strategy), 1);
    cdoEpoch.finalizeDefault(1, manager);
    vm.stopPrank();

    IdleCreditVault creditVault = IdleCreditVault(address(strategy));
    assertTrue(creditVault.defaultRecoveryFinalized(), 'subprecision recovery was not finalized');
    assertEq(creditVault.defaultRecoveryPrice(), 0, 'subprecision recovery stored a nonzero price');
    assertEq(creditVault.defaultRecoveryReserve(), 1, 'subprecision recovery dust was not reserved');
    assertEq(cdoEpoch.virtualPrice(address(AAtranche)), 0, 'subprecision recovery did not expose a zero AA price');
  }

  /// @notice Exact saved-NAV recovery checkpoints the price after a discounted mid-epoch deposit.
  function testFinalizeDefaultRepricesWhenRecoveredNavEqualsSavedNav() external {
    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 0);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    vm.stopPrank();
    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(10e18, 10e18);
    vm.stopPrank();

    uint256 initialDeposit = 100 * ONE_SCALE;
    idleCDO.depositAA(initialDeposit);
    _startEpochAndCheckPrices(0);

    vm.warp(cdoEpoch.epochEndDate() - 182.5 days);
    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    uint256 midEpochDeposit = 100 * ONE_SCALE;
    cdoEpoch.depositDuringEpoch(midEpochDeposit, address(AAtranche));

    uint256 savedNAV = initialDeposit + midEpochDeposit;
    uint256 trancheSupply = AAtranche.totalSupply();
    assertEq(cdoEpoch.lastNAVAA(), savedNAV, 'unexpected saved NAV after mid-epoch deposit');
    assertEq(cdoEpoch.priceAA(), ONE_SCALE, 'setup requires the pre-default stored price');

    deal(defaultUnderlying, borrower, 0);
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);
    _checkDefault();

    uint256 recovered = savedNAV + 1;
    deal(defaultUnderlying, manager, recovered);
    vm.startPrank(manager);
    underlying.approve(address(strategy), recovered);
    cdoEpoch.finalizeDefault(recovered, manager);
    vm.stopPrank();

    uint256 expectedPrice = savedNAV * ONE_TRANCHE / trancheSupply;
    assertEq(cdoEpoch.lastNAVAA(), savedNAV, 'exact recovery changed active NAV');
    assertEq(cdoEpoch.priceAA(), expectedPrice, 'exact recovery retained the stale stored price');
    assertEq(cdoEpoch.virtualPrice(address(AAtranche)), expectedPrice, 'virtual and stored prices differ');
    assertGt(expectedPrice, ONE_SCALE, 'setup did not create the material price correction');
  }

  function testFinalizeDefaultSupportsMultipleActiveTranches() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 aprSplit = 80_000;
    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 0);
    cdoEpoch.setIsAYSActive(false);
    vm.stopPrank();
    idleCDO.depositAA(amount);
    idleCDO.depositBB(amount);
    stdstore.target(address(cdoEpoch)).sig(cdoEpoch.trancheAPRSplitRatio.selector).checked_write(aprSplit);

    _startEpochAndCheckPrices(0);
    uint256 activeBalance = IdleCreditVault(address(strategy)).balanceOf(address(cdoEpoch));
    uint256 activeInterest = cdoEpoch.expectedEpochInterest();
    uint256 activeBasis = activeBalance + activeInterest;
    uint256 savedAA = cdoEpoch.lastNAVAA();
    uint256 savedBB = cdoEpoch.lastNAVBB();
    TranchesChainlinkOracle oracle = new TranchesChainlinkOracle(address(AAtranche), 5e16);
    uint256 activeBBBasis = activeBalance * savedBB / (savedAA + savedBB);
    activeBBBasis += activeInterest * (FULL_ALLOC - aprSplit) / FULL_ALLOC;
    _stopEpochAndCheckPrices(0, initialProvidedApr, 0);
    _checkDefault();
    vm.expectRevert(TranchesChainlinkOracle.DefaultRecoveryPending.selector);
    oracle.latestRoundData();

    uint256 recovered = activeBalance / 2;
    deal(defaultUnderlying, manager, recovered, true);
    vm.startPrank(manager);
    underlying.approve(address(strategy), recovered);
    cdoEpoch.finalizeDefault(recovered, manager);
    vm.stopPrank();

    uint256 recoveryPrice = IdleCreditVault(address(strategy)).defaultRecoveryPrice();
    uint256 activeFinalNAV = activeBasis * recoveryPrice / ONE_TRANCHE;
    uint256 expectedBB = activeBBBasis * recoveryPrice / ONE_TRANCHE;
    assertTrue(IdleCreditVault(address(strategy)).defaultRecoveryFinalized(), 'multi-tranche recovery was blocked');
    (, int256 answer,,,) = oracle.latestRoundData();
    assertEq(uint256(answer), cdoEpoch.virtualPrice(address(AAtranche)) * 95 / 100, 'oracle missed finalized AA price');
    assertEq(cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB(), activeFinalNAV, 'multi-tranche active NAV is not conserved');
    assertApproxEqAbs(cdoEpoch.lastNAVBB(), expectedBB, 5, 'multi-tranche BB recovery is wrong');
    assertApproxEqAbs(cdoEpoch.lastNAVAA(), activeFinalNAV - expectedBB, 5, 'multi-tranche AA recovery is wrong');
  }

  function testFinalizeDefaultAppliesRecoveryToTrancheInterestInclusiveBases() external {
    address pendingAAUser = makeAddr('mixed-default-pending-aa');
    address pendingBBUser = makeAddr('mixed-default-pending-bb');
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 performanceFee = 10_000;

    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, performanceFee, FULL_ALLOC, 0);
    cdoEpoch.setIsAYSActive(false);
    vm.stopPrank();

    idleCDO.depositAA(amount);
    idleCDO.depositBB(amount);
    _depositWithUser(pendingAAUser, amount, true);
    _depositWithUser(pendingBBUser, amount, false);
    stdstore.target(address(cdoEpoch)).sig(cdoEpoch.trancheAPRSplitRatio.selector).checked_write(uint256(80_000));

    vm.prank(pendingAAUser);
    uint256 pendingAABasis = cdoEpoch.requestWithdraw(0, address(AAtranche));
    vm.prank(pendingBBUser);
    uint256 pendingBBBasis = cdoEpoch.requestWithdraw(0, address(BBtranche));
    assertGt(pendingAABasis, amount, 'pending AA basis should retain request-time interest');
    assertGt(pendingBBBasis, amount, 'pending BB basis should retain request-time interest');

    uint256 recoveryPrice;
    {
      _startEpochAndCheckPrices(0);
      uint256 activePrincipal = IdleCreditVault(address(strategy)).balanceOf(address(cdoEpoch));
      uint256 activeInterest = cdoEpoch.expectedEpochInterest() - cdoEpoch.pendingWithdrawFees();
      activeInterest -= activeInterest * performanceFee / FULL_ALLOC;
      uint256 activeBasis = activePrincipal + activeInterest;
      uint256 savedAA = cdoEpoch.lastNAVAA();
      uint256 savedBB = cdoEpoch.lastNAVBB();
      uint256 savedNAV = savedAA + savedBB;
      uint256 grossBBBasis = activePrincipal * savedBB / savedNAV;
      uint256 bbInterest = activeInterest * 20_000 / FULL_ALLOC;
      uint256 activeBBBasis = grossBBBasis + bbInterest;
      uint256 activeAABasis = activeBasis - activeBBBasis;
      uint256 totalBasis = activeBasis + pendingAABasis + pendingBBBasis;

      deal(defaultUnderlying, borrower, 0);
      vm.warp(cdoEpoch.epochEndDate() + 1);
      vm.prank(manager);
      cdoEpoch.stopEpoch(0, 0);
      _checkDefault();

      uint256 recovered = totalBasis / 2;
      deal(defaultUnderlying, manager, recovered);
      vm.startPrank(manager);
      underlying.approve(address(strategy), recovered);
      cdoEpoch.finalizeDefault(recovered, manager);
      vm.stopPrank();

      recoveryPrice = IdleCreditVault(address(strategy)).defaultRecoveryPrice();
      uint256 expectedRecoveredAA = activeAABasis * recoveryPrice / ONE_TRANCHE;
      uint256 expectedRecoveredBB = activeBBBasis * recoveryPrice / ONE_TRANCHE;
      assertEq(cdoEpoch.trancheAPRSplitRatio(), 80_000, 'hard default should not rewrite the configured APR split');
      assertApproxEqAbs(cdoEpoch.lastNAVAA(), expectedRecoveredAA, 5, 'active AA recovery allocation is wrong');
      assertApproxEqAbs(cdoEpoch.lastNAVBB(), expectedRecoveredBB, 5, 'active BB recovery allocation is wrong');
      assertGt(cdoEpoch.lastNAVAA(), cdoEpoch.lastNAVBB(), 'configured AA interest share was not preserved');
    }

    uint256 balancePre = underlying.balanceOf(pendingAAUser);
    vm.prank(pendingAAUser);
    cdoEpoch.claimWithdrawRequest();
    uint256 pendingAAPayout = underlying.balanceOf(pendingAAUser) - balancePre;
    assertApproxEqAbs(
      pendingAAPayout,
      pendingAABasis * recoveryPrice / ONE_TRANCHE,
      5,
      'pending AA did not use the common recovery multiplier'
    );
    balancePre = underlying.balanceOf(pendingBBUser);
    vm.prank(pendingBBUser);
    cdoEpoch.claimWithdrawRequest();
    uint256 pendingBBPayout = underlying.balanceOf(pendingBBUser) - balancePre;
    assertApproxEqAbs(
      pendingBBPayout,
      pendingBBBasis * recoveryPrice / ONE_TRANCHE,
      5,
      'pending BB did not use the common recovery multiplier'
    );
  }

  function testFuzzDefaultRecoveryConservesValueAcrossActiveAndPendingTranches(
    uint32 _aaUnits,
    uint32 _bbUnits,
    uint32 _pendingAAUnits,
    uint32 _pendingBBUnits,
    uint32 _aprSplit,
    uint16 _recoveryBps,
    bool _pendingFirst
  ) external {
    DefaultRecoveryFuzzState memory exp;
    exp.amountAA = bound(uint256(_aaUnits), 100, 10_000) * ONE_SCALE;
    exp.amountBB = bound(uint256(_bbUnits), 100, 10_000) * ONE_SCALE;
    exp.pendingAmountAA = bound(uint256(_pendingAAUnits), 100, 10_000) * ONE_SCALE;
    exp.pendingAmountBB = bound(uint256(_pendingBBUnits), 100, 10_000) * ONE_SCALE;
    uint256 aprSplit = bound(uint256(_aprSplit), 1, FULL_ALLOC - 1);
    uint256 recoveryBps = bound(uint256(_recoveryBps), 1, 10_000);
    DefaultRecoveryUsers memory users;
    users.activeAA = makeAddr('fuzz-active-aa');
    users.activeBB = makeAddr('fuzz-active-bb');
    users.pendingAA = makeAddr('fuzz-pending-aa');
    users.pendingBB = makeAddr('fuzz-pending-bb');

    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 0);
    cdoEpoch.setIsAYSActive(false);
    vm.stopPrank();
    vm.startPrank(manager);
    IdleCreditVault(address(strategy)).setAprs(initialProvidedApr, initialProvidedApr);
    cdoEpoch.setInstantWithdrawParams(3 days, 1.5e18, true);
    vm.stopPrank();

    _depositWithUser(users.activeAA, exp.amountAA, true);
    _transferBurnedTrancheTokens(users.activeAA, true);
    _depositWithUser(users.activeBB, exp.amountBB, false);
    _transferBurnedTrancheTokens(users.activeBB, false);
    _depositWithUser(users.pendingAA, exp.pendingAmountAA, true);
    _depositWithUser(users.pendingBB, exp.pendingAmountBB, false);
    stdstore.target(address(cdoEpoch)).sig(cdoEpoch.trancheAPRSplitRatio.selector).checked_write(aprSplit);
    vm.prank(users.pendingAA);
    exp.pendingBasisAA = cdoEpoch.requestWithdraw(0, address(AAtranche));
    vm.prank(users.pendingBB);
    exp.pendingBasisBB = cdoEpoch.requestWithdraw(0, address(BBtranche));

    _startEpochAndCheckPrices(0);
    assertEq(cdoEpoch.pendingWithdrawFees(), 0, 'fuzz model requires zero pending fees');
    exp.savedAA = cdoEpoch.lastNAVAA();
    exp.savedBB = cdoEpoch.lastNAVBB();
    uint256 activeBalance = IdleCreditVault(address(strategy)).balanceOf(address(cdoEpoch));
    uint256 activeInterest = cdoEpoch.expectedEpochInterest();
    uint256 savedNAV = exp.savedAA + exp.savedBB;
    uint256 grossBBBasis = activeBalance * exp.savedBB / savedNAV;
    uint256 bbInterest = activeInterest * (FULL_ALLOC - aprSplit) / FULL_ALLOC;
    exp.activeBasis = activeBalance + activeInterest;
    exp.activeBBBasis = grossBBBasis + bbInterest;

    deal(defaultUnderlying, borrower, 0);
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);
    _checkDefault();

    uint256 totalBasis = exp.activeBasis + exp.pendingBasisAA + exp.pendingBasisBB;
    exp.recovered = totalBasis * recoveryBps / 10_000;
    deal(defaultUnderlying, manager, exp.recovered);
    vm.startPrank(manager);
    underlying.approve(address(strategy), exp.recovered);
    cdoEpoch.finalizeDefault(exp.recovered, manager);
    vm.stopPrank();

    exp.recoveryPrice = IdleCreditVault(address(strategy)).defaultRecoveryPrice();
    _assertActiveRecoveryModel(exp);
    _assertDefaultRecoveryClaims(exp, users, _pendingFirst);
  }

  function testFinalizedDefaultCannotReenableInstantWithdraws() external {
    uint256 amount = 10_000 * ONE_SCALE;
    idleCDO.depositAA(amount);

    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, 0);
    _checkDefault();

    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    uint256 pendingFees = cdoEpoch.pendingWithdrawFees();
    uint256 activeInterest = expectedInterest > pendingFees ? expectedInterest - pendingFees : 0;
    activeInterest = activeInterest * (FULL_ALLOC - cdoEpoch.fee()) / FULL_ALLOC;
    uint256 recovered = IdleCreditVault(address(strategy)).balanceOf(address(cdoEpoch)) + activeInterest;
    deal(defaultUnderlying, manager, recovered, true);
    vm.startPrank(manager);
    underlying.approve(address(strategy), recovered);
    cdoEpoch.finalizeDefault(recovered, manager);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.setInstantWithdrawParams(1, 0, false);
    vm.stopPrank();
  }

  function testFinalizeDefaultHaircutsPendingRedeemsAndActiveLpsWithSameRecoveryRatio() external {
    uint256 instantDelay = cdoEpoch.instantWithdrawDelay();
    uint256 instantAprDelta = cdoEpoch.instantWithdrawAprDelta();
    vm.prank(manager);
    cdoEpoch.setInstantWithdrawParams(instantDelay, instantAprDelta, true);

    address pendingUser = makeAddr('default-pending-user');
    address activeUser = makeAddr('default-active-user');
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 recoveryRatio = 7e17;

    _depositWithUser(pendingUser, amount, true);
    _depositWithUser(activeUser, amount, true);

    vm.prank(pendingUser);
    uint256 pendingClaimBasis = cdoEpoch.requestWithdraw(0, address(AAtranche));

    _startEpochAndCheckPrices(0);
    uint256 activeBasis = cdoEpoch.getContractValue() + cdoEpoch.expectedEpochInterest() - cdoEpoch.pendingWithdrawFees();
    uint256 recovered = (activeBasis + pendingClaimBasis) * recoveryRatio / ONE_TRANCHE;

    _stopEpochAndCheckPrices(0, initialProvidedApr, 0);
    _checkDefault();

    uint256 pricePreFinalize = cdoEpoch.virtualPrice(address(AAtranche));
    deal(defaultUnderlying, manager, recovered);
    vm.prank(manager);
    IERC20Detailed(defaultUnderlying).approve(address(strategy), recovered);
    vm.startPrank(owner);
    cdoEpoch.finalizeDefault(recovered, manager);
    vm.stopPrank();
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(manager), 0, 'recovery source was not pulled for the exact recovered amount');

    uint256 pricePostFinalize = cdoEpoch.virtualPrice(address(AAtranche));
    assertLt(pricePostFinalize, pricePreFinalize, 'virtual price should decrease after finalized default');
    assertEq(IdleCreditVault(address(strategy)).defaultRecoveryFinalized(), true, 'default recovery not finalized');
    assertApproxEqAbs(cdoEpoch.getContractValue(), activeBasis * recoveryRatio / ONE_TRANCHE, 5, 'active LP NAV not reduced by recovery ratio');

    uint256 pendingBalPre = IERC20Detailed(defaultUnderlying).balanceOf(pendingUser);
    vm.prank(pendingUser);
    cdoEpoch.claimWithdrawRequest();
    assertApproxEqAbs(
      IERC20Detailed(defaultUnderlying).balanceOf(pendingUser) - pendingBalPre,
      pendingClaimBasis * recoveryRatio / ONE_TRANCHE,
      5,
      'pending request was not haircut by recovery ratio'
    );

    uint256 pendingWithdrawsPre = IdleCreditVault(address(strategy)).pendingWithdraws();
    uint256 activeBalPre = IERC20Detailed(defaultUnderlying).balanceOf(activeUser);
    vm.startPrank(activeUser);
    uint256 postDefaultReceipt = cdoEpoch.requestWithdraw(0, address(AAtranche));
    assertEq(IdleCreditVault(address(strategy)).pendingWithdraws(), pendingWithdrawsPre, 'post-default request should not increase pendingWithdraws');
    assertEq(IdleCreditVault(address(strategy)).postDefaultRequests(activeUser), postDefaultReceipt, 'post-default receipt not tracked');
    cdoEpoch.claimWithdrawRequest();
    vm.stopPrank();
    assertApproxEqAbs(IERC20Detailed(defaultUnderlying).balanceOf(activeUser) - activeBalPre, postDefaultReceipt, 5, 'active LP did not receive recovered NAV');
    assertLe(IdleCreditVault(address(strategy)).defaultRecoveryReserve(), 10_000, 'recovery reserve dust too high');
  }

  function testFinalizeDefaultDistributesOverRecoveryProRata() external {
    address pendingUser = makeAddr('over-recovery-pending-user');
    address activeUser = makeAddr('over-recovery-active-user');
    uint256 amount = 10_000 * ONE_SCALE;

    _depositWithUser(pendingUser, amount, true);
    _depositWithUser(activeUser, amount, true);

    vm.prank(pendingUser);
    uint256 pendingClaimBasis = cdoEpoch.requestWithdraw(0, address(AAtranche));

    _startEpochAndCheckPrices(0);
    uint256 activeBasis = cdoEpoch.getContractValue() + cdoEpoch.expectedEpochInterest() - cdoEpoch.pendingWithdrawFees();
    uint256 recovered = (activeBasis + pendingClaimBasis) * 11 / 10;

    _stopEpochAndCheckPrices(0, initialProvidedApr, 0);
    _checkDefault();

    deal(defaultUnderlying, manager, recovered);
    vm.startPrank(manager);
    IERC20Detailed(defaultUnderlying).approve(address(strategy), recovered);
    cdoEpoch.finalizeDefault(recovered, manager);
    vm.stopPrank();

    IdleCreditVault creditVault = IdleCreditVault(address(strategy));
    assertGt(creditVault.defaultRecoveryPrice(), ONE_TRANCHE, 'recovery price should be above par');
    assertGt(cdoEpoch.getContractValue(), activeBasis, 'active LP NAV did not receive surplus recovery');

    uint256 pendingBalPre = IERC20Detailed(defaultUnderlying).balanceOf(pendingUser);
    vm.prank(pendingUser);
    cdoEpoch.claimWithdrawRequest();
    assertGt(IERC20Detailed(defaultUnderlying).balanceOf(pendingUser) - pendingBalPre, pendingClaimBasis, 'pending receipt did not receive surplus recovery');
  }

  function testFinalizeDefaultAboveParKeepsActiveTrancheInterestBasis() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 aprSplit = 80_000;

    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 0);
    cdoEpoch.setIsAYSActive(false);
    vm.stopPrank();
    idleCDO.depositAA(amount);
    idleCDO.depositBB(amount);
    stdstore.target(address(cdoEpoch)).sig(cdoEpoch.trancheAPRSplitRatio.selector).checked_write(aprSplit);

    _startEpochAndCheckPrices(0);
    uint256 savedAA = cdoEpoch.lastNAVAA();
    uint256 savedBB = cdoEpoch.lastNAVBB();
    uint256 savedNAV = savedAA + savedBB;
    uint256 activeBalance = IdleCreditVault(address(strategy)).balanceOf(address(cdoEpoch));
    uint256 activeInterest = cdoEpoch.expectedEpochInterest();
    uint256 activeBasis = activeBalance + activeInterest;
    uint256 activeBBBasis = activeBalance * savedBB / savedNAV;
    activeBBBasis += activeInterest * (FULL_ALLOC - aprSplit) / FULL_ALLOC;
    savedNAV = savedAA + activeBBBasis * savedAA / (activeBasis - activeBBBasis);

    deal(defaultUnderlying, borrower, 0);
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);
    _checkDefault();

    uint256 recovered = activeBasis * 11 / 10;
    deal(defaultUnderlying, manager, recovered);
    vm.startPrank(manager);
    underlying.approve(address(strategy), recovered);
    cdoEpoch.finalizeDefault(recovered, manager);
    vm.stopPrank();

    uint256 recoveryPrice = IdleCreditVault(address(strategy)).defaultRecoveryPrice();
    uint256 activeFinalNAV = activeBasis * recoveryPrice / ONE_TRANCHE;
    uint256 expectedBB = activeBBBasis * recoveryPrice / ONE_TRANCHE;
    uint256 splitPrecisionBound = (activeFinalNAV - savedNAV) / FULL_ALLOC + 5;
    assertEq(cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB(), activeFinalNAV, 'above-par active NAV is not conserved');
    assertApproxEqAbs(cdoEpoch.lastNAVBB(), expectedBB, splitPrecisionBound, 'above-par BB basis is wrong');
    assertApproxEqAbs(cdoEpoch.lastNAVAA(), activeFinalNAV - expectedBB, splitPrecisionBound, 'above-par AA basis is wrong');
  }

  function testFinalizeDefaultKeepsOldFundedReceiptAtPar() external {
    address oldUser = makeAddr('old-funded-user');
    address activeUser = makeAddr('new-default-active-user');
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 recoveryRatio = 7e17;

    _depositWithUser(oldUser, amount, true);
    vm.prank(oldUser);
    uint256 oldClaim = cdoEpoch.requestWithdraw(0, address(AAtranche));
    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    _depositWithUser(activeUser, amount, true);
    _startEpochAndCheckPrices(1);
    uint256 activeBasis = cdoEpoch.getContractValue() + cdoEpoch.expectedEpochInterest() - cdoEpoch.pendingWithdrawFees();
    uint256 recovered = activeBasis * recoveryRatio / ONE_TRANCHE;
    _stopEpochAndCheckPrices(1, initialProvidedApr, 0);
    _checkDefault();

    deal(defaultUnderlying, manager, recovered);
    vm.startPrank(manager);
    IERC20Detailed(defaultUnderlying).approve(address(strategy), recovered);
    cdoEpoch.finalizeDefault(recovered, manager);
    vm.stopPrank();

    uint256 reservePre = IdleCreditVault(address(strategy)).defaultRecoveryReserve();
    uint256 oldBalPre = IERC20Detailed(defaultUnderlying).balanceOf(oldUser);
    vm.prank(oldUser);
    cdoEpoch.claimWithdrawRequest();
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(oldUser) - oldBalPre, oldClaim, 'old funded claim not paid at par');
    assertEq(IdleCreditVault(address(strategy)).defaultRecoveryReserve(), reservePre, 'old claim consumed recovery reserve');
  }

  function testFinalizeDefaultClaimsOldFundedAndDefaultedRedeemsInOneCall() external {
    address user = makeAddr('mixed-funded-default-user');
    uint256 amount = 20_000 * ONE_SCALE;
    uint256 recoveryRatio = 7e17;

    _depositWithUser(user, amount, true);
    uint256 halfTrancheBal = IERC20Detailed(address(AAtranche)).balanceOf(user) / 2;
    vm.prank(user);
    uint256 oldClaim = cdoEpoch.requestWithdraw(halfTrancheBal, address(AAtranche));
    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    vm.prank(user);
    uint256 defaultClaimBasis = cdoEpoch.requestWithdraw(0, address(AAtranche));

    IdleCreditVault creditVault = IdleCreditVault(address(strategy));
    _startEpochAndCheckPrices(1);
    uint256 totalDefaultBasis =
      (cdoEpoch.getContractValue() + cdoEpoch.expectedEpochInterest() - cdoEpoch.pendingWithdrawFees() + creditVault.defaultPendingClaimBasis());
    uint256 recovered = totalDefaultBasis * recoveryRatio / ONE_TRANCHE;
    _stopEpochAndCheckPrices(1, initialProvidedApr, 0);
    _checkDefault();

    deal(defaultUnderlying, manager, recovered);
    vm.startPrank(manager);
    IERC20Detailed(defaultUnderlying).approve(address(strategy), recovered);
    cdoEpoch.finalizeDefault(recovered, manager);
    vm.stopPrank();

    uint256 reservePre = creditVault.defaultRecoveryReserve();
    uint256 balPre = IERC20Detailed(defaultUnderlying).balanceOf(user);
    vm.prank(user);
    cdoEpoch.claimWithdrawRequest();
    assertApproxEqAbs(
      IERC20Detailed(defaultUnderlying).balanceOf(user) - balPre,
      oldClaim + (defaultClaimBasis * recoveryRatio / ONE_TRANCHE),
      5,
      'old funded and defaulted claims should be paid in one call'
    );
    assertApproxEqAbs(
      reservePre - creditVault.defaultRecoveryReserve(),
      defaultClaimBasis * recoveryRatio / ONE_TRANCHE,
      5,
      'old funded claim should not consume recovery reserve'
    );
  }

  function testFinalizeDefaultHaircutsPendingInstantRedeems() external {
    uint256 instantDelay = cdoEpoch.instantWithdrawDelay();
    vm.prank(manager);
    cdoEpoch.setInstantWithdrawParams(instantDelay, 1000, false);

    address instantUser = makeAddr('default-instant-user');
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 recoveryRatio = 7e17;

    _depositWithUser(instantUser, amount, true);

    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr / 2, _expectedFundsEndEpoch());

    vm.prank(instantUser);
    uint256 instantClaimBasis = cdoEpoch.requestWithdraw(0, address(AAtranche));

    IdleCreditVault creditVault = IdleCreditVault(address(strategy));
    _startEpochAndCheckPrices(1);
    uint256 pendingInstant = creditVault.pendingInstantWithdraws();
    assertLt(pendingInstant, instantClaimBasis, 'instant request should be partially prefunded before default');
    uint256 prefundedInstant = instantClaimBasis - pendingInstant;

    vm.warp(block.timestamp + cdoEpoch.instantWithdrawDelay() + 1);
    vm.prank(manager);
    cdoEpoch.getInstantWithdrawFunds();
    _checkDefault();

    uint256 activeBasis = cdoEpoch.getContractValue() + cdoEpoch.expectedEpochInterest() - cdoEpoch.pendingWithdrawFees();
    uint256 totalBasis = activeBasis + creditVault.defaultPendingClaimBasis();
    uint256 targetReserve = totalBasis * recoveryRatio / ONE_TRANCHE;
    uint256 recovered = targetReserve - prefundedInstant;
    deal(defaultUnderlying, manager, recovered);
    vm.startPrank(manager);
    IERC20Detailed(defaultUnderlying).approve(address(strategy), recovered);
    cdoEpoch.finalizeDefault(recovered, manager);
    vm.stopPrank();
    assertApproxEqAbs(creditVault.defaultRecoveryReserve(), targetReserve, 5, 'prefunded instant not reserved');

    uint256 balPre = IERC20Detailed(defaultUnderlying).balanceOf(instantUser);
    vm.prank(instantUser);
    cdoEpoch.claimInstantWithdrawRequest();
    assertApproxEqAbs(
      IERC20Detailed(defaultUnderlying).balanceOf(instantUser) - balPre,
      instantClaimBasis * recoveryRatio / ONE_TRANCHE,
      5,
      'instant request was not haircut by recovery ratio'
    );
  }

  function testFinalizeDefaultClaimsFundedAndDefaultedInstantRedeemsInOneCall() external {
    uint256 instantDelay = cdoEpoch.instantWithdrawDelay();
    vm.prank(manager);
    cdoEpoch.setInstantWithdrawParams(instantDelay, 1000, false);

    address instantUser = makeAddr('mixed-default-instant-user');
    uint256 amount = 20_000 * ONE_SCALE;
    uint256 recoveryRatio = 7e17;
    uint256[3] memory claimData;

    _depositWithUser(instantUser, amount, true);
    idleCDO.depositAA(amount);

    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr / 2, _expectedFundsEndEpoch());

    uint256 userTrancheBal = IERC20Detailed(address(AAtranche)).balanceOf(instantUser);
    vm.prank(instantUser);
    claimData[0] = cdoEpoch.requestWithdraw(userTrancheBal / 2, address(AAtranche));

    _startEpochAndCheckPrices(1);
    vm.warp(block.timestamp + cdoEpoch.instantWithdrawDelay() + 1);
    _getInstantFunds();

    _stopEpochAndCheckPrices(1, initialProvidedApr / 4, _expectedFundsEndEpoch());

    vm.prank(instantUser);
    claimData[1] = cdoEpoch.requestWithdraw(0, address(AAtranche));

    IdleCreditVault creditVault = IdleCreditVault(address(strategy));
    _startEpochAndCheckPrices(2);
    uint256 pendingInstant = creditVault.pendingInstantWithdraws();
    assertGt(pendingInstant, 0, 'default instant request should remain unfunded');
    claimData[2] = claimData[1] - pendingInstant;

    vm.warp(block.timestamp + cdoEpoch.instantWithdrawDelay() + 1);
    vm.prank(manager);
    cdoEpoch.getInstantWithdrawFunds();
    _checkDefault();
    assertEq(cdoEpoch.allowInstantWithdraw(), false, 'mixed funded and unfunded instant claims should stay frozen');

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(instantUser);
    cdoEpoch.claimInstantWithdrawRequest();

    uint256 recovered =
      ((cdoEpoch.getContractValue() + cdoEpoch.expectedEpochInterest() - cdoEpoch.pendingWithdrawFees() + creditVault.defaultPendingClaimBasis())
          * recoveryRatio
          / ONE_TRANCHE) - claimData[2];
    deal(defaultUnderlying, manager, recovered);
    vm.startPrank(manager);
    IERC20Detailed(defaultUnderlying).approve(address(strategy), recovered);
    cdoEpoch.finalizeDefault(recovered, manager);
    vm.stopPrank();

    uint256 balPre = IERC20Detailed(defaultUnderlying).balanceOf(instantUser);
    vm.prank(instantUser);
    cdoEpoch.claimInstantWithdrawRequest();
    assertApproxEqAbs(
      IERC20Detailed(defaultUnderlying).balanceOf(instantUser) - balPre,
      claimData[0] + (claimData[1] * recoveryRatio / ONE_TRANCHE),
      5,
      'funded and defaulted instant receipts should be claimed together'
    );
    assertEq(IERC20Detailed(strategyToken).balanceOf(instantUser), 0, 'user has no strategy receipt left');
    assertEq(creditVault.instantWithdrawsRequests(instantUser), 0, 'instant requests should be fully cleared');
  }

  function testFinalizeDefaultHaircutsApr0PendingRedeemsWithAdjustedInterestBasis() external {
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);

    address pendingUser = makeAddr('default-apr0-pending-user');
    {
      uint256 amount = 10_000 * ONE_SCALE;
      _depositWithUser(pendingUser, amount, true);
      idleCDO.depositAA(amount);
    }

    _startEpochAndCheckPrices(0);
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);
    _forceLastEpochAprToZero();

    uint256 principal;
    {
      uint256 pendingUserTrancheBal = IERC20(AAtranche).balanceOf(pendingUser);
      vm.prank(pendingUser);
      principal = cdoEpoch.requestWithdraw(pendingUserTrancheBal / 2, address(AAtranche));
    }
    IdleCreditVault creditVault = IdleCreditVault(address(strategy));

    _startEpochAndCheckPrices(1);
    uint256 expectedPendingBasis;
    uint256 expectedActiveInterest;
    {
      uint256 poolInterest = 100 * ONE_SCALE;
      uint256 expectedApr0Interest = _calcApr0NetForPrincipal(poolInterest, cdoEpoch.getContractValue(), principal, principal, cdoEpoch.fee());
      expectedPendingBasis = principal + expectedApr0Interest;
      expectedActiveInterest = poolInterest - expectedApr0Interest;
    }

    deal(defaultUnderlying, borrower, 0);
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 100 * ONE_SCALE);
    _checkDefault();
    assertEq(cdoEpoch.expectedEpochInterest(), expectedActiveInterest, 'active default interest basis not stored');
    assertEq(creditVault.defaultPendingClaimBasis(), expectedPendingBasis, 'apr0 pending basis not adjusted');

    uint256 recovered = (cdoEpoch.getContractValue() + expectedActiveInterest + expectedPendingBasis) * 7e17 / ONE_TRANCHE;
    deal(defaultUnderlying, manager, recovered);
    vm.startPrank(manager);
    IERC20Detailed(defaultUnderlying).approve(address(strategy), recovered);
    cdoEpoch.finalizeDefault(recovered, manager);
    vm.stopPrank();
    assertEq(creditVault.defaultRecoveryFinalized(), true, 'default recovery not finalized');
    assertEq(creditVault.defaultRecoveryEpoch(), creditVault.epochNumber(), 'default recovery epoch mismatch');

    uint256 balPre = IERC20Detailed(defaultUnderlying).balanceOf(pendingUser);
    vm.prank(pendingUser);
    cdoEpoch.claimWithdrawRequest();
    assertApproxEqAbs(
      IERC20Detailed(defaultUnderlying).balanceOf(pendingUser) - balPre,
      expectedPendingBasis * 7e17 / ONE_TRANCHE,
      5,
      'apr0 pending request was not haircut on adjusted basis'
    );
  }

  function testPostDefaultWithdrawRequiresClaimingOpenPriorReceipt() external {
    address user = makeAddr('open-receipt-user');
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 recoveryRatio = 7e17;

    _depositWithUser(user, amount, true);
    uint256 trancheBal = IERC20(AAtranche).balanceOf(user);
    vm.prank(user);
    cdoEpoch.requestWithdraw(trancheBal / 2, address(AAtranche));

    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    _startEpochAndCheckPrices(1);
    uint256 activeBasis = cdoEpoch.getContractValue() + cdoEpoch.expectedEpochInterest() - cdoEpoch.pendingWithdrawFees();
    uint256 recovered = activeBasis * recoveryRatio / ONE_TRANCHE;
    _stopEpochAndCheckPrices(1, initialProvidedApr, 0);
    _checkDefault();

    deal(defaultUnderlying, manager, recovered);
    vm.startPrank(manager);
    IERC20Detailed(defaultUnderlying).approve(address(strategy), recovered);
    cdoEpoch.finalizeDefault(recovered, manager);
    vm.stopPrank();

    vm.prank(user);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.requestWithdraw(0, address(AAtranche));

    vm.startPrank(user);
    cdoEpoch.claimWithdrawRequest();
    uint256 postDefaultReceipt = cdoEpoch.requestWithdraw(0, address(AAtranche));
    vm.stopPrank();
    assertGt(postDefaultReceipt, 0, 'post-default request not created after old claim');
  }

  function testReceiptTransfersRemainDisabledAfterDefault() external {
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    uint256 amountWei = 10000 * ONE_SCALE;
    address user = makeAddr("user");

    // Seller creates a normal withdraw receipt that becomes claimable after the next successful stop.
    _depositWithUser(user, amountWei, true);
    vm.prank(user);
    uint256 claimAmount = cdoEpoch.requestWithdraw(0, address(AAtranche));

    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    assertEq(IERC20Detailed(address(strategy)).balanceOf(user), claimAmount, "user receipt balance is wrong");
    assertEq(IdleCreditVault(address(strategy)).withdrawsRequests(user), claimAmount, "user claim mapping is wrong");

    // Create a later epoch default.
    idleCDO.depositAA(amountWei);
    _startEpochAndCheckPrices(1);
    _stopEpochAndCheckPrices(1, initialProvidedApr, 0);
    assertTrue(cdoEpoch.defaulted(), "pool should default");

    // Receipt claims remain address-bound after default.
    vm.prank(user);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    IERC20Detailed(address(strategy)).transfer(makeAddr("buyer"), claimAmount);

    // The original holder can still redeem the matured request because the receipt stayed put.
    uint256 userUnderlyingPre = underlying.balanceOf(user);
    vm.prank(user);
    cdoEpoch.claimWithdrawRequest();
    assertEq(underlying.balanceOf(user) - userUnderlyingPre, claimAmount, "user could not redeem the matured receipt");
  }

  function testManagerCanOnlyClearLegacyReceiptTransferFlag() external {
    uint256 amountWei = 10000 * ONE_SCALE;
    address user = makeAddr('user');
    address buyer = makeAddr('buyer');
    IdleCreditVault creditVault = IdleCreditVault(address(strategy));

    _depositWithUser(user, amountWei, true);
    vm.prank(user);
    uint256 claimAmount = cdoEpoch.requestWithdraw(0, address(AAtranche));

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    creditVault.setCanTransfer(true);

    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());
    idleCDO.depositAA(amountWei);
    _startEpochAndCheckPrices(1);
    _stopEpochAndCheckPrices(1, initialProvidedApr, 0);
    assertTrue(cdoEpoch.defaulted(), "pool should default");

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(address(1));
    creditVault.setCanTransfer(false);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    creditVault.setCanTransfer(true);

    // Simulate upgrading a legacy deployment where the old manager flag was already true.
    stdstore.target(address(strategy)).sig(creditVault.canTransfer.selector).checked_write(true);
    assertTrue(creditVault.canTransfer(), 'legacy transfer flag was not set');

    vm.prank(user);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    IERC20Detailed(address(strategy)).transfer(buyer, claimAmount);
    vm.prank(user);
    IERC20Detailed(address(strategy)).approve(buyer, claimAmount);
    vm.prank(buyer);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    IERC20Detailed(address(strategy)).transferFrom(user, buyer, claimAmount);

    vm.prank(manager);
    creditVault.setCanTransfer(false);
    assertFalse(creditVault.canTransfer(), 'legacy transfer flag was not cleared');

    uint256 userBalancePre = underlying.balanceOf(user);
    vm.prank(user);
    cdoEpoch.claimWithdrawRequest();
    assertEq(underlying.balanceOf(user) - userBalancePre, claimAmount, 'original holder could not claim');
  }

  function testClaimInstantWithdrawRequest() external {
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    uint256 mintedAA = idleCDO.depositAA(amountWei);
    uint256 mintedBB = idleCDO.depositBB(amountWei);
    
    // run epoch 0
    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr / 2, _expectedFundsEndEpoch());

    IdleCreditVault _strategy = IdleCreditVault(address(strategy));
    // request instant withdraw (5000)
    uint256 requestedAA1 = cdoEpoch.requestWithdraw(mintedAA / 2, address(AAtranche));

    // do some intermediate deposits to check that everything works even when there are new deposits
    // deposit 15000 with this contract
    mintedAA = idleCDO.depositAA(amountWei);
    mintedBB = idleCDO.depositBB(amountWei / 2);

    // deposit 10000 with user1
    address user1 = makeAddr('user1');
    _depositWithUser(user1, amountWei, false);

    // request another instant withdraw for the same tranche (5000)
    uint256 requestedAA2 = cdoEpoch.requestWithdraw(mintedAA / 2, address(AAtranche));
    // request instant withdraw for the other tranche (5000 + (10000 + interest))
    uint256 requestedBB = cdoEpoch.requestWithdraw(0, address(BBtranche));

    assertEq(IERC20Detailed(strategyToken).balanceOf(address(this)), requestedAA1 + requestedAA2 + requestedBB, 'strategyToken bal is wrong for user');
    // tot requested is 25000 + interest
    assertEq(_strategy.instantWithdrawsRequests(address(this)), requestedAA1 + requestedAA2 + requestedBB, 'instantWithdrawsRequests for user is wrong');

    // start epoch
    _startEpochAndCheckPrices(1);

    uint256 balPre = IERC20Detailed(defaultUnderlying).balanceOf(address(this));

    // can redeem right away because new deposits are enough to cover all instant withdraws
    cdoEpoch.claimInstantWithdrawRequest();

    assertEq(IERC20Detailed(strategyToken).balanceOf(address(this)), 0, 'user has no strategy tokens');
    assertEq(
      IERC20Detailed(defaultUnderlying).balanceOf(address(this)) - balPre, requestedAA1 + requestedAA2 + requestedBB, 'claimInstantWithdrawRequest is wrong'
    );
    assertEq(_strategy.instantWithdrawsRequests(address(this)), 0, 'instantWithdrawsRequests after claim is wrong');

    // we start a new epoch with less apr so instant withdrawal are available
    _stopEpochAndCheckPrices(1, initialProvidedApr / 4, _expectedFundsEndEpoch());
    // make instant redeem request for user1
    vm.startPrank(user1);
    uint256 requestedAAUser1 = cdoEpoch.requestWithdraw(0, address(BBtranche));
    vm.stopPrank();

    _startEpochAndCheckPrices(2);

    // user cannot claim right away because there are no underlyings available and funds must be 
    // requested from the borrower
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.claimInstantWithdrawRequest();

    // skip to instant withdraw deadline
    vm.warp(block.timestamp + cdoEpoch.instantWithdrawDelay() + 1);
    // get pending instant withdraw funds from borrower
    _getInstantFunds();

    uint256 balUser1Pre = IERC20Detailed(defaultUnderlying).balanceOf(user1);

    // user can now claim
    vm.prank(user1);
    cdoEpoch.claimInstantWithdrawRequest();

    assertEq(IERC20Detailed(strategyToken).balanceOf(user1), 0, 'user1 has no strategy tokens');
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(user1) - balUser1Pre, requestedAAUser1, 'claimInstantWithdrawRequest for user1 is wrong');
    assertEq(_strategy.instantWithdrawsRequests(address(this)), 0, 'instantWithdrawsRequests after claim of user1 is wrong');
  }

  function testClaimInstantWithdrawRequestAfterAnEpoch() external {
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    uint256 mintedAA = idleCDO.depositAA(amountWei);
    
    // run epoch 0
    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr / 2, _expectedFundsEndEpoch());

    // request instant withdraw (5000)
    uint256 requestedAA1 = cdoEpoch.requestWithdraw(mintedAA / 2, address(AAtranche));

    // run epoch 1 (same apr for the next one)
    _startEpochAndCheckPrices(1);
    vm.warp(block.timestamp + cdoEpoch.instantWithdrawDelay() + 1);
    _getInstantFunds();
    // Here we could have claimed but we did not
    _stopEpochAndCheckPrices(1, initialProvidedApr / 2, _expectedFundsEndEpoch());

    // run epoch 2
    _startEpochAndCheckPrices(2);

    // claim right away as it was an old withdraw request
    uint256 balPre = IERC20Detailed(defaultUnderlying).balanceOf(address(this));
    cdoEpoch.claimInstantWithdrawRequest();
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(address(this)) - balPre, requestedAA1, 'claimInstantWithdrawRequest is wrong');
  }

  function testClaimInstantWithdrawRequestAfterAnEpochWithInstantWithdraw() external {
    _setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%

    uint256 amount = 10000;
    uint256 amountWei = amount * ONE_SCALE;

    // AARatio 50%
    uint256 mintedAA = idleCDO.depositAA(amountWei);
    
    // run epoch 0
    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr / 2, _expectedFundsEndEpoch());

    // request instant withdraw (5000)
    uint256 requestedAA1 = cdoEpoch.requestWithdraw(mintedAA / 2, address(AAtranche));

    // run epoch 1 (lower apr for the next one)
    _startEpochAndCheckPrices(1);
    vm.warp(block.timestamp + cdoEpoch.instantWithdrawDelay() + 1);
    _getInstantFunds();
    // Here we could have claimed but we did not
    _stopEpochAndCheckPrices(1, initialProvidedApr / 4, _expectedFundsEndEpoch());

    // request another instant withdraw
    uint256 requestedAA2 = cdoEpoch.requestWithdraw(0, address(AAtranche));

    // run epoch 2
    _startEpochAndCheckPrices(2);
    // if we claim right away it reverts as there are pending instant not fulfilled
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.claimInstantWithdrawRequest();

    // we still need to wait the instant withdraw delay
    vm.warp(block.timestamp + cdoEpoch.instantWithdrawDelay() + 1);
    _getInstantFunds();
    // claim right away as it was an old withdraw request
    uint256 balPre = IERC20Detailed(defaultUnderlying).balanceOf(address(this));
    cdoEpoch.claimInstantWithdrawRequest();
    assertEq(IERC20Detailed(defaultUnderlying).balanceOf(address(this)) - balPre, requestedAA1 + requestedAA2, 'claimInstantWithdrawRequest is wrong');
  }

  /// Tests inherited from TestIdleCDOBase/TestIdleCDOLossMgmt
  function _doDepositsWithInterest(uint256 aa, uint256 bb) internal override returns (uint256 priceAA, uint256 priceBB) {
    idleCDO.depositAA(aa);
    idleCDO.depositBB(bb);

    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, IdleCreditVault(address(strategy)).getApr(), _expectedFundsEndEpoch());

    priceAA = idleCDO.virtualPrice(address(AAtranche));
    priceBB = idleCDO.virtualPrice(address(BBtranche));
    assertGe(priceAA, ONE_SCALE - 1, 'AA price is >= 1');
    assertGe(priceBB, ONE_SCALE - 1, 'BB price is >= 1');
  }

  function testOnlyIdleCDO() public override {
    IdleCreditVault _strategy = IdleCreditVault(address(strategy));
    
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    _strategy.requestWithdraw(1, address(1), 1);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    _strategy.claimWithdrawRequest(address(1));
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    _strategy.requestInstantWithdraw(1, address(1));
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    _strategy.claimInstantWithdrawRequest(address(1));
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    _strategy.collectInstantWithdrawFunds(1);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    _strategy.collectWithdrawFunds(1);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    _strategy.sendInterestAndDeposits(1);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    _strategy.deposit(1);
  }

  function testAPRSplitRatioRedeems(uint16 _ratio, uint16 _redeemRatioAA, uint16 _redeemRatioBB) external virtual override {
    vm.assume(_ratio <= 1000 && _ratio > 0);
    // > 0 because it's a requirement of the withdraw
    vm.assume(_redeemRatioAA <= 1000 && _redeemRatioAA > 0);
    vm.assume(_redeemRatioBB <= 1000 && _redeemRatioBB > 0);

    uint256 amount = 1000 * ONE_SCALE;
    // to have the same scale as FULL_ALLOC and avoid 
    // `Too many global rejects` error in forge
    uint256 ratio = uint256(_ratio) * 100; 
    uint256 amountAA = amount * ratio / FULL_ALLOC;
    uint256 amountBB = amount - amountAA;
    idleCDO.depositAA(amountAA);
    idleCDO.depositBB(amountBB);

    // Set new block.height to avoid reentrancy check on deposit/withdraw
    vm.roll(block.number + 1);

    uint256 ratioRedeemAA = uint256(_redeemRatioAA) * 100; 
    uint256 ratioRedeemBB = uint256(_redeemRatioBB) * 100; 
    amountAA = AAtranche.balanceOf(address(this)) * ratioRedeemAA / FULL_ALLOC;
    amountBB = BBtranche.balanceOf(address(this)) * ratioRedeemBB / FULL_ALLOC;
    if (amountAA > 0) {
      cdoEpoch.requestWithdraw(amountAA, address(AAtranche));
    }
    if (amountBB > 0) {
      cdoEpoch.requestWithdraw(amountBB, address(BBtranche));
    }
    
    assertApproxEqAbs(idleCDO.trancheAPRSplitRatio(), _calcNewAPRSplit(idleCDO.getCurrentAARatio()), 2, 'split ratio on redeem');
  }

  function testRestoreOperations() external override {
    uint256 amount = 1000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    idleCDO.depositBB(amount);

    // call with non owner
    vm.expectRevert(GuardedLaunchUpgradable.NotAuthorized.selector);
    vm.prank(address(0xbabe));
    idleCDO.restoreOperations();

    // call with owner
    vm.startPrank(owner);
    idleCDO.emergencyShutdown();
    idleCDO.restoreOperations();
    vm.stopPrank();

    vm.roll(block.number + 1);

    cdoEpoch.requestWithdraw(0, address(AAtranche));
    cdoEpoch.requestWithdraw(0, address(BBtranche));
    idleCDO.depositAA(0);
    idleCDO.depositBB(0);
  }

  function testEmergencyShutdown() external override {
    uint256 amount = 10000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    idleCDO.depositBB(amount);

    // call with non owner
    vm.expectRevert(GuardedLaunchUpgradable.NotAuthorized.selector);
    vm.prank(address(0xbabe));
    idleCDO.emergencyShutdown();

    // call with owner
    vm.prank(owner);
    idleCDO.emergencyShutdown();

    vm.expectRevert(bytes("Pausable: paused")); // default
    idleCDO.depositAA(amount);
    vm.expectRevert(bytes("Pausable: paused")); // default
    idleCDO.depositBB(amount);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.requestWithdraw(amount, address(AAtranche));
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.requestWithdraw(amount, address(BBtranche));
  }

  function testRestoreOperationsDuringEpochOnlyRestoresMidEpochDeposits() external {
    uint256 amount = 10_000 * ONE_SCALE;
    idleCDO.depositAA(amount);

    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    vm.stopPrank();
    _startEpochAndCheckPrices(0);

    vm.prank(owner);
    cdoEpoch.emergencyShutdown();

    address user = makeAddr('emergency-mid-epoch-user');
    uint256 depositAmount = 1_000 * ONE_SCALE;
    deal(defaultUnderlying, user, depositAmount);
    vm.startPrank(user);
    underlying.approve(address(cdoEpoch), depositAmount);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));
    vm.stopPrank();

    vm.prank(owner);
    cdoEpoch.restoreOperations();

    assertTrue(cdoEpoch.paused(), 'ordinary operations must remain paused during the epoch');
    assertTrue(cdoEpoch.isEpochRunning(), 'restoration must not stop the epoch');
    vm.prank(user);
    cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));

    vm.expectRevert(bytes('Pausable: paused'));
    idleCDO.depositAA(ONE_SCALE);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.requestWithdraw(0, address(AAtranche));

    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch());
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);

    assertFalse(cdoEpoch.paused(), 'successful stop should fully reopen restored operations');
    assertTrue(cdoEpoch.allowAAWithdrawRequest(), 'AA requests should reopen after stop');
    assertTrue(cdoEpoch.allowBBWithdrawRequest(), 'BB requests should reopen after stop');
  }

  function testLegacyEmergencyStateRemainsClosedAfterUpgrade() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    vm.stopPrank();
    _startEpochAndCheckPrices(0);

    vm.prank(owner);
    cdoEpoch.emergencyShutdown();
    // The shutdown uses the legacy skipDefaultCheck slot, so no migration call or new flag is needed.

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.depositDuringEpoch(ONE_SCALE, address(AAtranche));

    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch());
    vm.warp(cdoEpoch.epochEndDate() + 1);
    uint256 newDuration = 7 days;
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(initialProvidedApr, 0, newDuration, 0);

    assertTrue(cdoEpoch.paused(), 'legacy emergency state should survive a successful stop');
    assertFalse(cdoEpoch.allowAAWithdrawRequest(), 'legacy emergency should keep AA requests disabled');
    assertFalse(cdoEpoch.allowBBWithdrawRequest(), 'legacy emergency should keep BB requests disabled');
    assertEq(cdoEpoch.epochDuration(), newDuration, 'emergency state should not suppress the requested duration');

    vm.prank(owner);
    cdoEpoch.restoreOperations();
    assertFalse(cdoEpoch.paused(), 'explicit restoration should clear legacy emergency state');
  }

  /// @notice A forced BB wipe must not reopen AA requests before the running epoch stops.
  function testForcedBBWipeDuringEpochKeepsAARequestsClosed() external {
    uint256 amount = 10_000 * ONE_SCALE;
    idleCDO.depositAA(amount * 9 / 10);
    idleCDO.depositBB(amount / 10);
    _startEpochAndCheckPrices(0);

    _createLoss(20_000);
    vm.prank(owner);
    cdoEpoch.updateAccounting();

    assertTrue(cdoEpoch.isEpochRunning(), 'forced accounting must not stop the epoch');
    assertTrue(cdoEpoch.paused(), 'BB exhaustion should pause the vault');
    assertFalse(cdoEpoch.allowAAWithdrawRequest(), 'AA requests must remain closed during the epoch');
    assertFalse(cdoEpoch.allowBBWithdrawRequest(), 'BB requests must remain closed after exhaustion');

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.requestWithdraw(0, address(AAtranche));
  }

  function testCheckMaxDecreaseDefault() external override {
    uint256 amount = 10000 * ONE_SCALE;
    uint256 amountAA = amount - amount / 50;
    uint256 amountBB = amount - amountAA;
    _doDepositsWithInterest(amountAA, amountBB);
    uint256 lossBps = 10_000;
    uint256 lossAmount = (cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB()) * lossBps / FULL_ALLOC;
    (uint256 expectedAAPrice, uint256 expectedBBPrice) = _expectedBBFirstPrices(lossAmount);
    _createLoss(lossBps);

    uint256 postAAPrice = idleCDO.virtualPrice(address(AAtranche));
    uint256 postBBPrice = idleCDO.virtualPrice(address(BBtranche));
    assertApproxEqAbs(postAAPrice, expectedAAPrice, 2, 'AA loss does not follow BB-first waterfall');
    assertApproxEqAbs(postBBPrice, expectedBBPrice, 2, 'BB loss does not follow BB-first waterfall');

    vm.startPrank(makeAddr('nonOwner'));
    vm.expectRevert(GuardedLaunchUpgradable.NotAuthorized.selector);
    IdleCDO(address(idleCDO)).updateAccounting();
    vm.stopPrank();

    vm.prank(idleCDO.owner());
    IdleCDO(address(idleCDO)).updateAccounting();

    assertEq(cdoEpoch.priceAA(), postAAPrice, 'AA saved price updated');
    assertEq(cdoEpoch.priceBB(), postBBPrice, 'BB saved price updated');
    assertTrue(cdoEpoch.paused(), 'exhausting BB should pause the vault');
    assertTrue(cdoEpoch.allowAAWithdrawRequest(), 'AA requests should remain available after BB exhaustion');
    assertFalse(cdoEpoch.allowBBWithdrawRequest(), 'BB requests should close after BB exhaustion');
  }

  // @dev A total active-position loss is crystallized at zero instead of looking uninitialized.
  function testDepositRedeemWithLossShutdown() external override {
    uint256 amount = 10000 * ONE_SCALE;
    idleCDO.depositAA(amount - amount / 50);
    idleCDO.depositBB(amount / 50);
    _createLoss(FULL_ALLOC);

    uint256 postAAPrice = idleCDO.virtualPrice(address(AAtranche));
    uint256 postBBPrice = idleCDO.virtualPrice(address(BBtranche));
    assertEq(postAAPrice, 0, 'AA wipe must be priced at zero');
    assertEq(postBBPrice, 0, 'BB wipe must be priced at zero');

    vm.expectRevert(IdleCDO.Default.selector);
    idleCDO.depositAA(amount);

    vm.prank(idleCDO.owner());
    IdleCDO(address(idleCDO)).updateAccounting();
    assertEq(cdoEpoch.lastNAVAA(), 0, 'AA NAV should be zero');
    assertEq(cdoEpoch.lastNAVBB(), 0, 'BB NAV should be zero');
    assertEq(cdoEpoch.priceAA(), 0, 'AA saved price should be zero');
    assertEq(cdoEpoch.priceBB(), 0, 'BB saved price should be zero');

    vm.expectRevert(bytes("Pausable: paused"));
    idleCDO.depositAA(1);
    vm.expectRevert(bytes("Pausable: paused"));
    idleCDO.depositBB(1);
  }

  function testDepositWithLossSocialized(uint256 depositAmountAARatio) external override {
    vm.assume(depositAmountAARatio >= 0);
    vm.assume(depositAmountAARatio <= FULL_ALLOC);

    uint256 amountAA = 10000 * ONE_SCALE * depositAmountAARatio / FULL_ALLOC;
    uint256 amountBB = 10000 * ONE_SCALE * (FULL_ALLOC - depositAmountAARatio) / FULL_ALLOC;
    uint256 preAAPrice = idleCDO.virtualPrice(address(AAtranche));
    uint256 preBBPrice = idleCDO.virtualPrice(address(BBtranche));

    idleCDO.depositAA(amountAA);
    idleCDO.depositBB(amountBB);

    uint256 unclaimedFees = idleCDO.unclaimedFees();

    // deposit underlying to the strategy
    _cdoHarvest(true);
    uint256 lossPerc = 250;
    // now let's simulate a loss by decreasing strategy price
    // curr price - about 0.25%
    _createLoss(lossPerc);

    uint256 lossAmount = (cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB()) * lossPerc / FULL_ALLOC;
    (uint256 expectedAAPrice, uint256 expectedBBPrice) = _expectedBBFirstPrices(lossAmount);
    uint256 postAAPrice = idleCDO.virtualPrice(address(AAtranche));
    uint256 postBBPrice = idleCDO.virtualPrice(address(BBtranche));

    assertApproxEqAbs(postAAPrice, expectedAAPrice, 2, "AA price after BB-first loss");
    assertApproxEqAbs(postBBPrice, expectedBBPrice, 2, "BB price after BB-first loss");

    // seniors lost
    assertApproxEqAbs(cdoEpoch.priceAA(), preAAPrice, 0, "AA price not updated until new interaction");
    assertApproxEqAbs(cdoEpoch.priceBB(), preBBPrice, 0, "BB price not updated until new interaction");
    assertApproxEqAbs(idleCDO.unclaimedFees(), unclaimedFees, 0, "Fees did not increase");
  }

  function testDepositWithLossCovered() external override {
    uint256 amount = 10000 * ONE_SCALE;
    // fee is set to 10% and release block period to 0
    uint256 preAAPrice = idleCDO.virtualPrice(address(AAtranche));
    uint256 preBBPrice = idleCDO.virtualPrice(address(BBtranche));

    // AARatio 50%
    idleCDO.depositAA(amount);
    idleCDO.depositBB(amount);

    uint256 lossBps = 10_000;
    uint256 unclaimedFees = idleCDO.unclaimedFees();

    _createLoss(lossBps);

    uint256 lossAmount = (cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB()) * lossBps / FULL_ALLOC;
    (uint256 expectedAAPrice, uint256 expectedBBPrice) = _expectedBBFirstPrices(lossAmount);
    uint256 postAAPrice = idleCDO.virtualPrice(address(AAtranche));
    uint256 postBBPrice = idleCDO.virtualPrice(address(BBtranche));
    assertApproxEqAbs(postBBPrice, expectedBBPrice, 2, "BB price after loss");
    assertApproxEqAbs(postAAPrice, expectedAAPrice, 2, "AA price after loss");
    assertApproxEqAbs(cdoEpoch.priceAA(), preAAPrice, 1, "AA price not updated until new interaction");
    assertApproxEqAbs(cdoEpoch.priceBB(), preBBPrice, 1, "BB price not updated until new interaction");
    assertApproxEqAbs(idleCDO.unclaimedFees(), unclaimedFees, 1, "Fees did not increase");
  }

  function testRedeemWithLossCovered() external override {
    uint256 amount = 10000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    idleCDO.depositBB(amount);

    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(initialProvidedApr, 0);

    uint256 lossBps = 10_000;
    uint256 lossAmount = (cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB()) * lossBps / FULL_ALLOC;
    uint256 expectedAA = amount == 0 ? 0 : IERC20(AAtranche).balanceOf(address(this)) * (amount - (lossAmount > amount ? lossAmount - amount : 0)) / AAtranche.totalSupply();
    uint256 expectedBB = amount == 0 ? 0 : IERC20(BBtranche).balanceOf(address(this)) * (amount > lossAmount ? amount - lossAmount : 0) / BBtranche.totalSupply();
    _createLoss(lossBps);

    // redeem all
    uint256 resAA = cdoEpoch.requestWithdraw(0, address(AAtranche));
    uint256 resBB = cdoEpoch.requestWithdraw(0, address(BBtranche));

    assertApproxEqAbs(resAA, expectedAA, 2, "AA request after loss is wrong");
    assertApproxEqAbs(resBB, expectedBB, 2, "BB request after loss is wrong");

    assertApproxEqAbs(IERC20(AAtranche).balanceOf(address(this)), 0, 1, "AAtranche bal");
    assertApproxEqAbs(IERC20(BBtranche).balanceOf(address(this)), 0, 1, "BBtranche bal");
    assertLe(underlying.balanceOf(address(this)), initialBal, "underlying bal increased");
  }

  // @dev The inherited test name is retained, but Credit Vault losses use a BB-first waterfall.
  function testRedeemWithLossSocialized(uint256 depositAmountAARatio) external override {
    vm.assume(depositAmountAARatio >= 0);
    vm.assume(depositAmountAARatio <= FULL_ALLOC);

    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(initialProvidedApr, 0);

    uint256 amountAA = 10000 * ONE_SCALE * depositAmountAARatio / FULL_ALLOC;
    uint256 amountBB = 10000 * ONE_SCALE * (FULL_ALLOC - depositAmountAARatio) / FULL_ALLOC;

    idleCDO.depositAA(amountAA);
    idleCDO.depositBB(amountBB);

    // now let's simulate a loss by decreasing strategy price
    // curr price - about 0.25%
    uint256 lossBps = 250;
    uint256 lossAmount = (cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB()) * lossBps / FULL_ALLOC;
    (uint256 expectedAAPrice, uint256 expectedBBPrice) = _expectedBBFirstPrices(lossAmount);
    _createLoss(lossBps);

    uint256 priceAA = idleCDO.virtualPrice(address(AAtranche));
    uint256 priceBB = idleCDO.virtualPrice(address(BBtranche));

    if (amountBB != 0 && lossAmount >= cdoEpoch.lastNAVBB()) {
      vm.expectRevert(IdleCDO.Default.selector);
      cdoEpoch.requestWithdraw(0, address(AAtranche));
      return;
    }

    uint256 expectedAA = amountAA == 0 ? 0 : IERC20(AAtranche).balanceOf(address(this)) * (amountAA - (lossAmount > amountBB ? lossAmount - amountBB : 0)) / AAtranche.totalSupply();
    uint256 expectedBB = amountBB == 0 ? 0 : IERC20(BBtranche).balanceOf(address(this)) * (amountBB > lossAmount ? amountBB - lossAmount : 0) / BBtranche.totalSupply();

    // redeem all
    uint256 resAA;
    if (depositAmountAARatio > 0) {
      resAA = cdoEpoch.requestWithdraw(0, address(AAtranche));
    }

    uint256 resBB;
    if (depositAmountAARatio < FULL_ALLOC) {
      resBB = cdoEpoch.requestWithdraw(0, address(BBtranche));
    }

    if (depositAmountAARatio > 0) {
      assertApproxEqAbs(resAA, expectedAA, 2, 'AA amount after loss');
      assertApproxEqAbs(priceAA, expectedAAPrice, 2, "AA price after loss");
    } else {
      assertApproxEqRel(resAA, amountAA, 1, "AA amount not changed");
    }

    if (depositAmountAARatio < FULL_ALLOC) {
      assertApproxEqAbs(resBB, expectedBB, 2, 'BB amount after loss');
      assertApproxEqAbs(priceBB, expectedBBPrice, 2, 'BB price after loss');
    } else {
      assertApproxEqRel(resBB, amountBB, 1, "BB amount not changed");
    }

    assertApproxEqAbs(IERC20(AAtranche).balanceOf(address(this)), 0, 1, "AAtranche bal");
    assertApproxEqAbs(IERC20(BBtranche).balanceOf(address(this)), 0, 1, "BBtranche bal");
    assertLe(underlying.balanceOf(address(this)), initialBal, "underlying bal increased");
  }

  function testOnlyKeyringUsersCanInteract() external {
    address keyring = address(1);

    vm.prank(owner);
    cdoEpoch.setKeyringParams(keyring, 1);

    vm.mockCall(keyring, abi.encodeWithSelector(IKeyring.checkCredential.selector), abi.encode(false));

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    idleCDO.depositAA(1e18);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    idleCDO.depositBB(1e18);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.requestWithdraw(0, address(AAtranche));

    vm.mockCall(keyring, abi.encodeWithSelector(IKeyring.checkCredential.selector), abi.encode(true));

    idleCDO.depositAA(10**3);
    idleCDO.depositBB(10**3);
    cdoEpoch.requestWithdraw(0, address(AAtranche));

    vm.clearMockedCalls();
  }

  function testRequestOnlyInterest() external {
    uint256 amount = 100 * ONE_SCALE;
    uint256 trancheTokens = idleCDO.depositAA(amount);
    _transferBurnedTrancheTokens(address(this), true);
    trancheTokens += 10**3;

    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    vm.stopPrank();

    // Set new block.height to avoid reentrancy check on deposit/withdraw
    vm.roll(block.number + 1);

    // calculate how much tranches tokens should be redeemed to 
    // get only *net* interest of principal deposited for next epoch
    uint256 currPrice = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 maxWithdrawable = cdoEpoch.maxWithdrawable(address(this), address(AAtranche));
    uint256 newPrice = maxWithdrawable * ONE_TRANCHE_TOKEN / trancheTokens;
    uint256 trancheTokensRequested = (newPrice - currPrice) * trancheTokens / newPrice;

    // calculate *net* interest for pending withdraw
    (uint256 interestPendingWithdraw,) = _calcInterestForTranche(address(AAtranche), trancheTokensRequested);
    
    uint256 interest = (newPrice - currPrice) * trancheTokens / ONE_TRANCHE_TOKEN;
    uint256 requested = cdoEpoch.requestWithdraw(trancheTokensRequested, address(AAtranche));
    assertApproxEqAbs(requested, interest, 1, "interest request is wrong");

    // start epoch
    _startEpochAndCheckPrices(0);
    // stop epoch.
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    uint256 balPre = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    assertEq(underlying.balanceOf(address(this)) - balPre, requested, 'interest redeemed is wrong');

    // contract value will be eq to 
    // initial amount - requested amount + interest for the epoch + interest for pending withdraw
    assertApproxEqAbs(cdoEpoch.getContractValue(), amount - interest + cdoEpoch.lastEpochInterest() + interestPendingWithdraw, 1, 'contract value is wrong');
  }

  function testClosePool() external {
    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    vm.stopPrank();

    IdleCDOEpochVariant _vault = IdleCDOEpochVariant(address(idleCDO));

    // deposit 10000 with this contract
    uint256 balThisPre = underlying.balanceOf(address(this));
    uint256 amountWei = 10000 * ONE_SCALE;
    uint256 mintedAA = idleCDO.depositAA(amountWei);

    // deposit 10000 with user1
    address user1 = makeAddr('user1');
    uint256 balUser1Pre = underlying.balanceOf(user1);
    _depositWithUser(user1, amountWei, true);

    // request a normal withdraw before starting epoch with this contract
    cdoEpoch.requestWithdraw(mintedAA / 2, address(AAtranche));

    // start epoch
    _startEpochAndCheckPrices(0);
    // stop epoch
    _stopEpochAndCheckPrices(0, initialProvidedApr / 2, _expectedFundsEndEpoch());

    // request an instant withdraw to check that this also work
    vm.prank(user1);
    cdoEpoch.requestWithdraw(mintedAA / 2, address(AAtranche));

    // start epoch 1
    _startEpochAndCheckPrices(1);

    // borrower wants to close the pool so manager will set newApr = 0 and interest = 1 (special case indicating
    // that all funds should be paid back at stop epoch)
    address _manager = IdleCreditVault(_vault.strategy()).manager();
    uint256 totFunds = _expectedFundsEndEpoch() + _vault.getContractValue();
    uint256 _expectedInterest = cdoEpoch.expectedEpochInterest();
    uint256 fees = _expectedInterest * cdoEpoch.fee() / FULL_ALLOC;
    uint256 strategyTokensBalPre = IERC20Detailed(address(strategy)).balanceOf(address(_vault));
    uint256 AAPricePre = cdoEpoch.virtualPrice(address(AAtranche));

    // skip to instant withdraw deadline
    vm.warp(block.timestamp + cdoEpoch.instantWithdrawDelay() + 1);
    // get pending instant withdraw funds from borrower
    _getInstantFunds();

    // stop epoch
    deal(defaultUnderlying, borrower, totFunds);
    vm.startPrank(_manager);
    vm.warp(_vault.epochEndDate() + 1);
    _vault.stopEpoch(0, 1);
    vm.stopPrank();

    uint256 AAPricePos = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 strategyTokensBalPost = IERC20Detailed(address(strategy)).balanceOf(address(_vault));
    assertApproxEqAbs(strategyTokensBalPost, strategyTokensBalPre + _expectedInterest - fees, 1, 'IdleCDO has wrong amount of strategyTokens');
    assertGt(AAPricePos, AAPricePre, 'AA price did not increase');
    assertApproxEqAbs(AAPricePos, 1.02e6, 0.01e6, 'AA price is wrong after stop epoch');

    assertApproxEqAbs(_vault.lastEpochInterest(), _expectedInterest - fees, 1, 'lastEpochInterest is wrong');
    assertEq(_vault.epochEndDate(), 0, 'epochEndDate is wrong');
    assertEq(_vault.allowInstantWithdraw(), true, 'allowInstantWithdraw is wrong');
    assertEq(_vault.epochDuration(), 0, 'epochDuration is wrong');
    assertEq(_vault.disableInstantWithdraw(), true, 'disableInstantWithdraw is wrong');

    // new epochs cannot be started
    vm.startPrank(_manager);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    _vault.startEpoch();
    vm.stopPrank();

    // request and claim with user1
    vm.startPrank(user1);
    cdoEpoch.requestWithdraw(0, address(AAtranche));
    cdoEpoch.claimWithdrawRequest();
    // claim also the prev instant request
    cdoEpoch.claimInstantWithdrawRequest();
    vm.stopPrank();
    assertGt(underlying.balanceOf(user1), balUser1Pre, 'Bal for user1 did not increase');

    // request and claim with this contract
    cdoEpoch.requestWithdraw(0, address(AAtranche));
    cdoEpoch.claimWithdrawRequest();
    assertGt(underlying.balanceOf(address(this)), balThisPre, 'Bal for this contract did not increase');
  }

  function testClosePoolWithDurationLeavesDurationClosed() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);
    _startEpochAndCheckPrices(0);

    uint256 grossPrincipal = strategyToken.balanceOf(address(cdoEpoch));
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    deal(defaultUnderlying, borrower, grossPrincipal + expectedInterest);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(0, 1, 7 days, 0);

    assertFalse(cdoEpoch.defaulted(), 'funded close should not default');
    assertFalse(cdoEpoch.isEpochRunning(), 'close should stop the epoch');
    assertEq(cdoEpoch.epochDuration(), 0, 'duration wrapper must not reopen a closed pool');
    assertEq(cdoEpoch.epochEndDate(), 0, 'closed pool must have no end date');
  }

  function testClosePoolWithDurationRejectsLossBeforeStateChanges() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);
    _startEpochAndCheckPrices(0);

    uint256 endDatePre = cdoEpoch.epochEndDate();
    uint256 durationPre = cdoEpoch.epochDuration();
    uint256 expectedInterestPre = cdoEpoch.expectedEpochInterest();
    uint256 strategyBalancePre = strategyToken.balanceOf(address(cdoEpoch));

    vm.warp(endDatePre + 1);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(0, 1, 7 days, ONE_SCALE);

    assertTrue(cdoEpoch.isEpochRunning(), 'rejected close must leave the epoch running');
    assertFalse(cdoEpoch.defaulted(), 'rejected close must not default');
    assertEq(cdoEpoch.epochEndDate(), endDatePre, 'rejected close changed the end date');
    assertEq(cdoEpoch.epochDuration(), durationPre, 'rejected close changed the duration');
    assertEq(cdoEpoch.expectedEpochInterest(), expectedInterestPre, 'rejected close changed expected interest');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), strategyBalancePre, 'rejected close changed strategy balance');
  }

  function testClosePoolWithUnderlyingInContract() external {
    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    vm.stopPrank();

    IdleCDOEpochVariant _vault = IdleCDOEpochVariant(address(idleCDO));
    address _manager = IdleCreditVault(_vault.strategy()).manager();

    // deposit 10000 with this contract
    idleCDO.depositAA(10000 * ONE_SCALE);

    // start epoch
    _startEpochAndCheckPrices(0);

    // calc the exact amount the borrower should pay when closing the epoch
    uint256 totFunds = _expectedFundsEndEpoch() + _vault.getContractValue();
    deal(defaultUnderlying, borrower, totFunds + 1);

    // 'maliciously' send underlyings to the contract to default the borrower
    deal(defaultUnderlying, address(_vault), 100);

    // stop epoch
    vm.startPrank(_manager);
    vm.warp(_vault.epochEndDate() + 1);
    _vault.stopEpoch(0, 1);
    vm.stopPrank();

    assertEq(_vault.defaulted(), false, 'borrower defaulted');
  }

  function testDonatedUnderlyingDoesNotChangeVirtualPrice() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 donation = 1_000 * ONE_SCALE;

    idleCDO.depositAA(amount);

    uint256 priceAAPre = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 contractValuePre = cdoEpoch.getContractValue();

    _donateToken(address(this), donation + ONE_SCALE);
    underlying.transfer(address(cdoEpoch), donation);

    assertEq(cdoEpoch.getContractValue(), contractValuePre + donation, "raw donation should still be visible in NAV");
    assertEq(cdoEpoch.virtualPrice(address(AAtranche)), priceAAPre, "AA virtual price should ignore raw donations");

    vm.roll(block.number + 1);
    idleCDO.depositAA(ONE_SCALE);

    assertApproxEqAbs(cdoEpoch.virtualPrice(address(AAtranche)), priceAAPre, 1, "AA virtual price should not dump after skim");
  }

  function testDonatedUnderlyingDoesNotChangeMaxWithdrawable() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 donation = 1_000 * ONE_SCALE;

    idleCDO.depositAA(amount);

    uint256 maxWithdrawablePre = cdoEpoch.maxWithdrawable(address(this), address(AAtranche));

    _donateToken(address(this), donation);
    underlying.transfer(address(cdoEpoch), donation);

    assertEq(cdoEpoch.maxWithdrawable(address(this), address(AAtranche)), maxWithdrawablePre, 'maxWithdrawable should ignore raw donations');

    vm.roll(block.number + 1);
    uint256 requested = cdoEpoch.requestWithdraw(0, address(AAtranche));

    assertEq(requested, maxWithdrawablePre, "requestWithdraw should match donation-free preview");
  }

  function testDonatedUnderlyingDoesNotChangeImpliedVirtualPrice() external {
    IdleCreditVaultImpliedPrice impliedPrice = new IdleCreditVaultImpliedPrice();
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 donation = 1_000 * ONE_SCALE;
    uint256 managementFeeRate = 1_000; // 1%

    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, managementFeeRate);
    idleCDO.depositAA(amount);

    _startEpochAndCheckPrices(0);

    uint256 duration = cdoEpoch.epochDuration();
    vm.warp(cdoEpoch.epochEndDate() - (duration / 2));

    uint256 impliedPricePre = impliedPrice.impliedVirtualPrice(address(AAtranche));

    _donateToken(address(this), donation);
    underlying.transfer(address(cdoEpoch), donation);

    assertEq(impliedPrice.impliedVirtualPrice(address(AAtranche)), impliedPricePre, 'implied virtual price should ignore raw donations');
  }

  function testSetFeeParamsIgnoresDonationWhenCheckpointingManagementFee() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 donation = 1_000 * ONE_SCALE;
    uint256 managementFeeRate = 1_000; // 1%

    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, managementFeeRate);
    idleCDO.depositAA(amount);

    uint256 elapsed = 365 days;
    vm.warp(block.timestamp + elapsed);

    _donateToken(address(this), donation);
    underlying.transfer(address(cdoEpoch), donation);

    _setFeeParams(TL_MULTISIG, cdoEpoch.fee(), cdoEpoch.feeSplit(), managementFeeRate);

    assertEq(cdoEpoch.unclaimedFees(), _calcManagementFee(amount, managementFeeRate, elapsed), 'management fee checkpoint should ignore raw donations');
  }

  function testDepositDuringEpochSkimsDonationBeforeLimitCheck() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 depositAmount = 1_000 * ONE_SCALE;
    uint256 donation = 1_000 * ONE_SCALE;

    idleCDO.depositAA(amount);

    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    cdoEpoch.setBBDepositEnabled(false);
    cdoEpoch._setLimit(cdoEpoch.getContractValue() + depositAmount);
    vm.stopPrank();

    _startEpochAndCheckPrices(0);
    vm.warp(cdoEpoch.epochEndDate() - (cdoEpoch.epochDuration() / 2));

    vm.prank(owner);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);

    uint256 feeReceiverBalPre = underlying.balanceOf(cdoEpoch.feeReceiver());
    _donateToken(address(this), donation);
    underlying.transfer(address(cdoEpoch), donation);

    address user = makeAddr("midEpochDonationLimit");
    deal(defaultUnderlying, user, depositAmount);

    vm.startPrank(user);
    IERC20Detailed(defaultUnderlying).approve(address(cdoEpoch), depositAmount);
    uint256 minted = cdoEpoch.depositDuringEpoch(depositAmount, address(AAtranche));
    vm.stopPrank();

    assertGt(minted, 0, "mid-epoch deposit should succeed");
    assertEq(underlying.balanceOf(cdoEpoch.feeReceiver()) - feeReceiverBalPre, donation, "donation should be skimmed");
  }

  function testStartEpochSkimsDonationBeforeExpectedInterest() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 donation = 1_000 * ONE_SCALE;

    idleCDO.depositAA(amount);

    uint256 expectedInterest = _calcInterest(cdoEpoch.getContractValue());
    uint256 feeReceiverBalPre = underlying.balanceOf(cdoEpoch.feeReceiver());

    _donateToken(address(this), donation);
    underlying.transfer(address(cdoEpoch), donation);

    vm.prank(manager);
    cdoEpoch.startEpoch();

    assertEq(cdoEpoch.expectedEpochInterest(), expectedInterest, "donation should not increase expected interest");
    assertEq(underlying.balanceOf(cdoEpoch.feeReceiver()) - feeReceiverBalPre, donation, "donation should be skimmed");
  }

  function testStartEpochFailedBorrowerSendDoesNotLeaveUnderlyingOnCDO() external {
    uint256 amount = 10_000 * ONE_SCALE;

    idleCDO.depositAA(amount);

    uint256 strategyUnderlyingPre = underlying.balanceOf(address(strategy));
    uint256 feeReceiverBalPre = underlying.balanceOf(cdoEpoch.feeReceiver());

    vm.mockCallRevert(
      address(underlying), abi.encodeWithSelector(bytes4(keccak256('transfer(address,uint256)')), borrower, amount), bytes('borrower transfer failed')
    );

    vm.prank(manager);
    cdoEpoch.startEpoch();
    vm.clearMockedCalls();

    assertEq(cdoEpoch.defaulted(), true, "pool should default");
    assertEq(underlying.balanceOf(address(cdoEpoch)), 0, "raw underlyings should not remain on CDO");
    assertEq(underlying.balanceOf(address(strategy)), strategyUnderlyingPre, "funds should return to strategy");
    assertEq(underlying.balanceOf(cdoEpoch.feeReceiver()), feeReceiverBalPre, "fee receiver should not get borrower funds");
  }

  function testDefaultedVaultCannotBeUnpausedOrRestartedBeforeFinalization() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);
    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, 0);
    _checkDefault();

    vm.prank(owner);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.unpause();

    vm.warp(block.timestamp + cdoEpoch.bufferPeriod() + 1);
    vm.prank(manager);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.startEpoch();
  }

  function testUpdateAccountingSkimsDonationBeforeAccounting() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 donation = 1_000 * ONE_SCALE;

    idleCDO.depositAA(amount);

    uint256 priceAAPre = cdoEpoch.priceAA();
    uint256 lastNAVAAPre = cdoEpoch.lastNAVAA();
    uint256 feeReceiverBalPre = underlying.balanceOf(cdoEpoch.feeReceiver());

    _donateToken(address(this), donation);
    underlying.transfer(address(cdoEpoch), donation);

    vm.prank(owner);
    IdleCDO(address(cdoEpoch)).updateAccounting();

    assertEq(cdoEpoch.priceAA(), priceAAPre, "saved AA price should not account raw donations");
    assertEq(cdoEpoch.lastNAVAA(), lastNAVAAPre, "saved AA NAV should not account raw donations");
    assertEq(underlying.balanceOf(cdoEpoch.feeReceiver()) - feeReceiverBalPre, donation, "donation should be skimmed");
  }

  function testStopEpochWithDuration() external {
    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    IdleCreditVault(address(strategy)).setMaxApr(0);
    vm.stopPrank();

    IdleCDOEpochVariant _vault = IdleCDOEpochVariant(address(idleCDO));
    address _manager = IdleCreditVault(_vault.strategy()).manager();
    uint256 bufferPeriodPre = _vault.bufferPeriod();

    // deposit 10000 with this contract
    idleCDO.depositAA(10000 * ONE_SCALE);

    // start epoch
    _startEpochAndCheckPrices(0);
    // give funds to borrower for repaying
    uint256 totFunds = _expectedFundsEndEpoch();
    deal(defaultUnderlying, borrower, totFunds);

    // stop epoch with new duration
    vm.startPrank(_manager);
    vm.warp(_vault.epochEndDate() + 1);
    _vault.stopEpochWithDuration(initialProvidedApr, 0, 3 days, 0);
    vm.stopPrank();

    // check some params done in stopEpoch to see if called properly
    assertEq(IdleCreditVault(address(strategy)).getApr(), _scaleAprWithBuffer(initialProvidedApr), 'apr is wrong');
    assertEq(IdleCreditVault(address(strategy)).epochNumber(), 1, 'epochNumber is wrong');
    assertEq(_vault.isEpochRunning(), false, 'isEpochRunning is wrong');
    assertEq(_vault.expectedEpochInterest(), 0, 'expectedEpochInterest is wrong');
    assertEq(_vault.defaulted(), false, 'borrower defaulted');
    // check that epoch duration is updated
    assertEq(_vault.epochDuration(), 3 days, 'epoch duration is wrong');
    // check that bufferPeriod did not change
    assertEq(bufferPeriodPre, _vault.bufferPeriod(), 'buffer period changed');
  }

  function testStopEpochDonatedAssets() external {
    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    vm.stopPrank();

    IdleCDOEpochVariant _vault = IdleCDOEpochVariant(address(idleCDO));
    address _manager = IdleCreditVault(_vault.strategy()).manager();

    // deposit 1 with this contract
    idleCDO.depositAA(1 * ONE_SCALE);

    // start epoch
    _startEpochAndCheckPrices(0);

    // donate assets to the pool whose fee is greater than the expected interest
    _donateToken(address(this), 100 * ONE_SCALE);
    underlying.transfer(address(idleCDO), 100 * ONE_SCALE);

    // give funds to borrower for repaying
    uint256 totFunds = _expectedFundsEndEpoch();
    deal(defaultUnderlying, borrower, totFunds);

    // stop epoch with new duration
    vm.startPrank(_manager);
    vm.warp(_vault.epochEndDate() + 1);
    _vault.stopEpoch(initialProvidedApr, 0);
    vm.stopPrank();

    // assert epoch is stopped
    assertEq(_vault.isEpochRunning(), false, 'Epoch was stopped');
  }

  /// @notice Every APR setter rejects manager edits during an epoch and rolls back both APR fields.
  function testAprGuardAllSettersDuringEpoch() external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    idleCDO.depositAA(1000 * ONE_SCALE);
    _startEpochAndCheckPrices(0);
    uint256 beforeScaled = cv.lastApr();
    uint256 beforeUnscaled = cv.unscaledApr();
    vm.startPrank(manager);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cv.setAprs(5e18, 6e18);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cv.setAprsWithBuffer(5e18, 30 days, 1 days);
    vm.stopPrank();
    assertEq(cv.lastApr(), beforeScaled);
    assertEq(cv.unscaledApr(), beforeUnscaled);
  }

  /// @notice Factory configuration can set APRs before the strategy has a whitelisted CDO.
  function testAprGuardBeforeCdoSetup() external {
    IdleCreditVault fresh = new IdleCreditVault();
    fresh.setAprs(5e18, 6e18);
    assertEq(fresh.lastApr(), 6e18);
    assertEq(fresh.unscaledApr(), 5e18);
  }

  /// @notice Managers retain access to all APR setters between epochs.
  function testAprGuardBufferSetters() external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    vm.startPrank(manager);
    cv.setAprs(6e18, 7e18);
    assertEq(cv.lastApr(), 7e18);
    assertEq(cv.unscaledApr(), 6e18);
    cv.setAprsWithBuffer(8e18, 30 days, 1 days);
    vm.stopPrank();
    assertEq(cv.lastApr(), 8e18 * uint256(31) / 30);
    assertEq(cv.unscaledApr(), 8e18);
  }

  function testSetAprs() external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cv.setAprs(1, 2);

    vm.prank(manager);
    cv.setAprs(3, 4);

    assertEq(cv.getApr(), 4, 'apr is wrong');
    assertEq(cv.unscaledApr(), 3, 'unscaledApr is wrong');
  }

  /// @notice The removed APR selector cannot change either rate, during or between epochs.
  function testRemovedSetAprReverts(bool running) external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    idleCDO.depositAA(1000 * ONE_SCALE);
    if (running) _startEpochAndCheckPrices(0);
    uint256 beforeScaled = cv.lastApr();
    uint256 beforeUnscaled = cv.unscaledApr();
    vm.expectRevert();
    vm.prank(manager);
    ILegacyCreditVaultApr(address(cv)).setApr(5e18);
    assertEq(cv.lastApr(), beforeScaled);
    assertEq(cv.unscaledApr(), beforeUnscaled);
  }

  /// @notice Both paired setters update the APR used to select instant withdrawals during the buffer.
  function testAprDropDuringBufferEnablesInstantWithdraw(bool withBuffer) external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    idleCDO.depositAA(1000 * ONE_SCALE);
    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());
    assertEq(cdoEpoch.lastEpochApr(), initialProvidedApr);
    vm.startPrank(manager);
    if (withBuffer) {
      cv.setAprsWithBuffer(5e18, cdoEpoch.epochDuration(), cdoEpoch.bufferPeriod());
    } else {
      cv.setAprs(5e18, _scaleAprWithBuffer(5e18));
    }
    vm.stopPrank();
    assertEq(cv.unscaledApr(), 5e18);
    assertEq(cv.lastApr(), _scaleAprWithBuffer(5e18));
    uint256 requested = cdoEpoch.requestWithdraw(0, address(AAtranche));
    assertGt(requested, 0);
    assertEq(cv.instantWithdrawsRequests(address(this)), requested);
    assertEq(cv.withdrawsRequests(address(this)), 0);
  }

  /// @notice The buffer setter enforces the scaled APR cap and rolls back both rates on failure.
  function testSetAprsWithBufferRespectsMaxApr() external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));

    vm.prank(owner);
    cv.setMaxApr(4);

    vm.prank(manager);
    cv.setAprsWithBuffer(2, 1 days, 1 days);
    assertEq(cv.getApr(), 4, 'apr is wrong after capped set');
    assertEq(cv.unscaledApr(), 2);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cv.setAprsWithBuffer(3, 1 days, 1 days);

    assertEq(cv.getApr(), 4, 'apr should stay unchanged after revert');
    assertEq(cv.unscaledApr(), 2);
  }

  function testSetAprsRevertsAndRollsBackWhenScaledAprAboveMaxApr() external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));

    vm.prank(owner);
    cv.setMaxApr(4);

    vm.prank(manager);
    cv.setAprs(3, 4);

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cv.setAprs(5, 5);

    assertEq(cv.getApr(), 4, 'apr should stay unchanged after revert');
    assertEq(cv.unscaledApr(), 3, 'unscaledApr should roll back after revert');
  }

  function testRequestAndClaimBeforeFirstEpoch() external {
    address user1 = makeAddr("user1");
    address user2 = makeAddr("user2");
    _depositWithUser(user1, 10000 * ONE_SCALE, true);
    _depositWithUser(user2, 10000 * ONE_SCALE, true);

    vm.startPrank(user1);
    cdoEpoch.requestWithdraw(0, address(AAtranche));
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    // user1 tries to claim and steal from user 1 without waiting
    cdoEpoch.claimWithdrawRequest();
    vm.stopPrank();
  }

  function testPocWithdrawDos() external {
    // We check if donating assets to the pool causes the last withdrawer to be unable to withdraw
    // due to not minting strategyTokens on donations. Sherlock audit finding
    address alice = vm.addr(0x1);
    address bob = vm.addr(0x2);
    address _strategyToken = cdoEpoch.strategy();

    uint256 initialAlice = 10000e6;
    uint256 initialBob = 1000e6;
    deal(defaultUnderlying, alice, initialAlice);
    deal(defaultUnderlying, bob, initialBob);
    // to pay for interest
    deal(defaultUnderlying, borrower, 200000e6);

    // Alice deposit 9000 USDC.
    vm.startPrank(alice);
    IERC20Detailed(defaultUnderlying).approve(address(idleCDO), type(uint256).max);
    idleCDO.depositAA(9000e6);
    vm.stopPrank();

    // Bob deposit 1000 USDC
    vm.startPrank(bob);
    IERC20Detailed(defaultUnderlying).approve(address(idleCDO), type(uint256).max);
    idleCDO.depositAA(1000e6);
    vm.stopPrank();

    // start epoch
    _toggleEpoch(true, 0, 0);

    // close pool
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.startPrank(manager);
    cdoEpoch.stopEpoch(0, 1);
    vm.stopPrank();

    vm.startPrank(alice);
    // donate 1000 USDC to the contract
    IERC20Detailed(defaultUnderlying).transfer(address(cdoEpoch), 1000e6);
    // request withdraw for the max amount before the tx reverts
    cdoEpoch.requestWithdraw(0, cdoEpoch.AATranche());
    cdoEpoch.claimWithdrawRequest();
    uint256 afterBalance = IERC20Detailed(defaultUnderlying).balanceOf(alice);
    vm.stopPrank();

    // Alice will lose money because she donated assets
    assertLt(afterBalance, initialAlice, 'Alice balance increased');
    
    // request withdraw for all and claim right away given that pool is closed
    vm.startPrank(bob);
    cdoEpoch.requestWithdraw(0, cdoEpoch.AATranche());
    cdoEpoch.claimWithdrawRequest();
    afterBalance = IERC20Detailed(defaultUnderlying).balanceOf(bob);
    _strategyToken = cdoEpoch.strategy();
    vm.stopPrank();

    // Bob is unaffected by the donation
    assertGt(afterBalance, initialBob, 'Bob balance decreased');
  }

  function testStopEpochWithDurationLossOnlyOwnerOrManager() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);
    // isolate loss effect by running the epoch at apr = 0
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);
    _startEpochAndCheckPrices(0);

    uint256 lossAmount = 100 * ONE_SCALE;
    uint256 duration = cdoEpoch.epochDuration();

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(makeAddr("nonOwner"));
    cdoEpoch.stopEpochWithDuration(0, 0, duration, lossAmount);
    uint256 contractValuePre = cdoEpoch.getContractValue();
    uint256 priceAAPre = cdoEpoch.virtualPrice(address(AAtranche));

    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(0, 0, duration, lossAmount);

    uint256 contractValuePost = cdoEpoch.getContractValue();
    uint256 priceAAPost = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 expectedAAPricePost = priceAAPre * contractValuePost / contractValuePre;

    assertEq(contractValuePost, contractValuePre - lossAmount, "contract value is wrong after loss");
    assertLt(priceAAPost, priceAAPre, "AA price should decrease after loss");
    assertApproxEqAbs(priceAAPost, expectedAAPricePost, 1, "AA price is not proportionally reduced");
    assertEq(cdoEpoch.defaulted(), false, "pool should not be defaulted");
  }

  /// @notice A fixed-rate loss stop waives active interest in both cash and minted modes.
  /// @param minted Whether settlement uses minted interest instead of borrower cash.
  function testStopEpochWithDurationLossWaivesFixedInterest(bool minted) external {
    _setFeeParams(TL_MULTISIG, 10_000, FULL_ALLOC, 0);
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(minted);
    idleCDO.depositAA(10_000 * ONE_SCALE);
    _startEpochAndCheckPrices(0);
    assertGt(cdoEpoch.expectedEpochInterest(), 0, 'test requires positive expected interest');
    uint256 feesBefore = underlying.balanceOf(TL_MULTISIG);
    uint256 duration = cdoEpoch.epochDuration();
    // No receipt funding is due, so this stop must not collect expected interest.
    deal(defaultUnderlying, borrower, 0, true);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(5e18, 0, duration, 1_000 * ONE_SCALE);

    assertEq(cdoEpoch.getContractValue(), 9_000 * ONE_SCALE, 'loss stop credited interest');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), 9_000 * ONE_SCALE, 'wrong strategy backing');
    assertEq(cdoEpoch.lastEpochInterest(), 0, 'active interest was not waived');
    assertEq(cdoEpoch.expectedEpochInterest(), 0, 'expected interest was not cleared');
    assertEq(cdoEpoch.unclaimedFees(), 0, 'performance fee charged on waived interest');
    assertEq(underlying.balanceOf(TL_MULTISIG), feesBefore, 'unexpected cash fee');
    assertEq(AAtranche.balanceOf(TL_MULTISIG), 0, 'unexpected fee shares');
    assertEq(IdleCreditVault(address(strategy)).unscaledApr(), 5e18, 'next APR was not set');
    assertFalse(cdoEpoch.isEpochRunning(), 'epoch did not stop');
    assertFalse(cdoEpoch.defaulted(), 'zero-interest stop defaulted');
  }

  /// @notice With AYS enabled, no senior interest is distributed before a junior-only loss.
  function testStopEpochWithDurationFixedLossUsesBBFirstWithoutInterest() external {
    idleCDO.depositAA(9_000 * ONE_SCALE);
    idleCDO.depositBB(1_000 * ONE_SCALE);
    _startEpochAndCheckPrices(0);
    assertEq(cdoEpoch.trancheAPRSplitRatio(), 81_000, 'test requires the adaptive split');
    assertGt(cdoEpoch.expectedEpochInterest(), 0, 'test requires fixed interest');
    uint256 duration = cdoEpoch.epochDuration();
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(initialProvidedApr, 0, duration, 500 * ONE_SCALE);
    assertEq(cdoEpoch.lastNAVAA(), 9_000 * ONE_SCALE, 'AA received waived interest');
    assertEq(cdoEpoch.lastNAVBB(), 500 * ONE_SCALE, 'BB did not absorb the exact loss');
    assertEq(cdoEpoch.lastEpochInterest(), 0, 'loss stop distributed interest');
  }

  /// @notice A positive interest argument, including the close sentinel, cannot accompany a loss.
  /// @param interest Positive raw stop argument to reject.
  function testFuzzStopEpochWithDurationLossRejectsPositiveInterest(uint256 interest) external {
    interest = bound(interest, 1, type(uint256).max);
    idleCDO.depositAA(10_000 * ONE_SCALE);
    _startEpochAndCheckPrices(0);
    uint256 duration = cdoEpoch.epochDuration();
    uint256 expectedInterest = cdoEpoch.expectedEpochInterest();
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.stopEpochWithDuration(initialProvidedApr, interest, duration, ONE_SCALE);
    assertTrue(cdoEpoch.isEpochRunning(), 'rejected stop changed epoch state');
    assertEq(cdoEpoch.expectedEpochInterest(), expectedInterest, 'rejected stop changed interest');
  }

  function testStopEpochWithDurationLargeLossUsesBBFirstWaterfall() external {
    uint256 amount = 10_000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    idleCDO.depositBB(amount);

    // isolate loss effect
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);
    _startEpochAndCheckPrices(0);

    uint256 duration = cdoEpoch.epochDuration();
    uint256 lossAmount = 11_000 * ONE_SCALE;
    uint256 preAAPrice = cdoEpoch.virtualPrice(address(AAtranche));

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(0, 0, duration, lossAmount);

    assertEq(cdoEpoch.defaulted(), false, 'borrower default flag should remain false');
    assertEq(cdoEpoch.paused(), true, 'BB exhaustion should pause the pool');
    assertEq(cdoEpoch.allowAAWithdrawRequest(), true, 'AA requests should remain enabled');
    assertEq(cdoEpoch.allowBBWithdrawRequest(), false, 'BB requests should be disabled');
    assertApproxEqAbs(cdoEpoch.virtualPrice(address(AAtranche)), preAAPrice * 90_000 / FULL_ALLOC, 2, 'AA spillover loss is wrong');
    assertEq(cdoEpoch.virtualPrice(address(BBtranche)), 0, 'BB should absorb loss first');
  }

  function testStopEpochWithDurationExactAAOnlyWipeIsTerminal() external {
    uint256 amount = 10_000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);
    _startEpochAndCheckPrices(0);

    uint256 duration = cdoEpoch.epochDuration();
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(0, 0, duration, amount);

    assertTrue(cdoEpoch.paused(), 'an exact AA-only wipe should be terminal');
    assertEq(cdoEpoch.lastNAVAA(), 0, 'AA NAV should be zero');
    assertEq(cdoEpoch.virtualPrice(address(AAtranche)), 0, 'AA wipe must stay priced at zero');
    assertEq(cdoEpoch.virtualPrice(address(BBtranche)), ONE_SCALE, 'unused BB should remain uninitialized');

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(owner);
    cdoEpoch.restoreOperations();
  }

  function testStopEpochWithDurationExactBBOnlyWipeIsTerminal() external {
    uint256 amount = 10_000 * ONE_SCALE;
    idleCDO.depositBB(amount);
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);
    _startEpochAndCheckPrices(0);

    uint256 duration = cdoEpoch.epochDuration();
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(0, 0, duration, amount);

    assertTrue(cdoEpoch.paused(), 'an exact BB-only wipe should be terminal');
    assertEq(cdoEpoch.lastNAVBB(), 0, 'BB NAV should be zero');
    assertEq(cdoEpoch.virtualPrice(address(BBtranche)), 0, 'BB wipe must stay priced at zero');
    assertEq(cdoEpoch.virtualPrice(address(AAtranche)), ONE_SCALE, 'unused AA should remain uninitialized');

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(owner);
    cdoEpoch.restoreOperations();
  }

  function testStopEpochWithDurationPendingReceiptCanLeaveExactActiveWipe() external {
    address activeUser = makeAddr('active-wipe-user');
    address pendingUser = makeAddr('pending-wipe-user');
    uint256 amount = 10_000 * ONE_SCALE;

    vm.prank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 0);
    _depositWithUser(activeUser, amount, true);
    // A one-unit pending receipt makes the final surviving recovery unit directly claimable,
    // avoiding unrelated per-user payout dust in this terminal active-NAV regression.
    _depositWithUser(pendingUser, 1, true);

    vm.prank(pendingUser);
    cdoEpoch.requestWithdraw(0, address(AAtranche));
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);
    _startEpochAndCheckPrices(0);

    uint256 activeBasis = cdoEpoch.getContractValue();
    uint256 pendingBasis = IdleCreditVault(address(strategy)).pendingWithdraws();
    uint256 lossAmount = activeBasis + pendingBasis - 1;
    uint256 duration = cdoEpoch.epochDuration();
    deal(defaultUnderlying, borrower, 1);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(0, 0, duration, lossAmount);

    assertTrue(cdoEpoch.paused(), 'an exact active wipe should be terminal');
    assertEq(cdoEpoch.lastNAVAA(), 0, 'active AA NAV should be zero');
    assertEq(cdoEpoch.virtualPrice(address(AAtranche)), 0, 'active AA shares must stay priced at zero');

    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(owner);
    cdoEpoch.restoreOperations();

    uint256 pendingBalancePre = underlying.balanceOf(pendingUser);
    vm.prank(pendingUser);
    cdoEpoch.claimWithdrawRequest();
    assertEq(underlying.balanceOf(pendingUser) - pendingBalancePre, 1, 'pending receipt should retain the final recovery unit');
  }

  function testWipedClassDoesNotReceiveLaterGains() external {
    vm.prank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 0);
    idleCDO.depositAA(10_000 * ONE_SCALE);
    idleCDO.depositBB(ONE_SCALE);

    _simulateStrategyTokenLoss(ONE_SCALE);
    vm.prank(owner);
    cdoEpoch.updateAccounting();

    assertEq(cdoEpoch.lastNAVAA(), 10_000 * ONE_SCALE, 'AA should be protected by BB');
    assertEq(cdoEpoch.lastNAVBB(), 0, 'the loss should wipe BB');
    assertTrue(cdoEpoch.paused(), 'BB exhaustion should pause the vault');

    vm.prank(owner);
    cdoEpoch.restoreOperations();

    uint256 gain = 100 * ONE_SCALE;
    deal(address(strategy), address(cdoEpoch), 10_000 * ONE_SCALE + gain, true);
    vm.prank(owner);
    cdoEpoch.updateAccounting();

    assertEq(cdoEpoch.lastNAVAA(), 10_000 * ONE_SCALE + gain, 'AA should receive the later gain');
    assertEq(cdoEpoch.lastNAVBB(), 0, 'later gains must not revive wiped BB');
  }

  function testMintedInterestFeesUseAAAfterBBWipe() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);
    idleCDO.depositBB(ONE_SCALE);

    _simulateStrategyTokenLoss(ONE_SCALE);
    vm.prank(owner);
    cdoEpoch.updateAccounting();
    assertEq(cdoEpoch.lastNAVAA(), 10_000 * ONE_SCALE, 'test setup should protect AA');
    assertEq(cdoEpoch.lastNAVBB(), 0, 'test setup did not wipe BB');

    vm.startPrank(owner);
    cdoEpoch.restoreOperations();
    cdoEpoch.setFeeParams(TL_MULTISIG, 10_000, FULL_ALLOC, 0);
    cdoEpoch.setIsInterestMinted(true);
    IdleCreditVault(address(strategy)).setMaxApr(0);
    vm.stopPrank();
    stdstore.target(address(strategy)).sig(
      IdleCreditVault(address(strategy)).totEpochDeposits.selector
    ).checked_write(uint256(0));

    vm.prank(manager);
    cdoEpoch.startEpoch();
    uint256 feeSharesPre = AAtranche.balanceOf(TL_MULTISIG);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 100 * ONE_SCALE);

    assertGt(cdoEpoch.lastNAVAA(), 10_000 * ONE_SCALE, 'AA did not receive minted interest');
    assertEq(cdoEpoch.lastNAVBB(), 0, 'minted interest revived wiped BB');
    assertGt(AAtranche.balanceOf(TL_MULTISIG), feeSharesPre, 'fee shares were not minted in AA');
    assertFalse(cdoEpoch.paused(), 'AA-only stop should complete normally');
  }

  function testStopEpochWithDurationLossHaircutsPendingWithdrawReceipts() external {
    address user1 = makeAddr('user1');
    address user2 = makeAddr('user2');
    uint256 amount = 10_000 * ONE_SCALE;

    _depositWithUser(user1, amount, true);
    _depositWithUser(user2, amount, true);

    uint256 requested;
    vm.startPrank(user1);
    requested = cdoEpoch.requestWithdraw(0, address(AAtranche));
    vm.stopPrank();

    assertEq(IdleCreditVault(address(strategy)).pendingWithdraws(), requested, 'pendingWithdraws should match request');

    _startEpochAndCheckPrices(0);

    uint256 duration = cdoEpoch.epochDuration();
    uint256 lossAmount = 500 * ONE_SCALE;
    uint256 expectedClaim = _expectedLossAdjustedClaim(
      cdoEpoch.getContractValue(),
      cdoEpoch.pendingWithdrawFees(),
      cdoEpoch.pendingWithdrawFees(),
      cdoEpoch.fee(),
      cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB(),
      requested,
      lossAmount
    );
    uint256 totFunds = _expectedFundsEndEpoch();
    deal(defaultUnderlying, borrower, totFunds);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(initialProvidedApr, 0, duration, lossAmount);

    assertEq(IdleCreditVault(address(strategy)).pendingWithdraws(), 0, 'pending withdraws should be funded');

    uint256 balPre = IERC20Detailed(defaultUnderlying).balanceOf(user1);
    vm.prank(user1);
    cdoEpoch.claimWithdrawRequest();
    uint256 claimed = underlying.balanceOf(user1) - balPre;
    assertLt(claimed, requested, 'claim should be haircutted');
    assertApproxEqAbs(claimed, expectedClaim, 5, 'claim should match proportional pending recovery');
  }

  function testStopEpochWithDurationCashLossUsesActualFeeOrdering() external {
    uint256 performanceFeeRate = 10_000; // 10%
    uint256 managementFeeRate = 2_000; // 2% annualized
    _setFeeParams(TL_MULTISIG, performanceFeeRate, FULL_ALLOC, managementFeeRate);
    address pendingUser = makeAddr('cash-fee-loss-pending-user');
    uint256 amount = 10_000 * ONE_SCALE;
    _depositWithUser(pendingUser, amount, true);
    idleCDO.depositAA(amount);

    vm.prank(pendingUser);
    uint256 pendingBasis = cdoEpoch.requestWithdraw(0, address(AAtranche));
    _startEpochAndCheckPrices(0);

    uint256 duration = cdoEpoch.epochDuration();
    uint256 lossAmount = 500 * ONE_SCALE;
    vm.warp(cdoEpoch.epochEndDate() + 1);

    uint256 activeNavBeforeManagementFee = cdoEpoch.getContractValue();
    uint256 carriedFees = cdoEpoch.unclaimedFees();
    uint256 accruedManagementFee = _calcManagementFee(activeNavBeforeManagementFee, managementFeeRate, block.timestamp - cdoEpoch.latestHarvestBlock());
    uint256 expectedClaim = _expectedLossAdjustedClaim(
      activeNavBeforeManagementFee - accruedManagementFee,
      cdoEpoch.pendingWithdrawFees(),
      cdoEpoch.pendingWithdrawFees(),
      performanceFeeRate,
      cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB(),
      pendingBasis,
      lossAmount
    );

    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch(), true);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(initialProvidedApr, 0, duration, lossAmount);

    uint256 balancePre = underlying.balanceOf(pendingUser);
    vm.prank(pendingUser);
    cdoEpoch.claimWithdrawRequest();
    assertApproxEqAbs(underlying.balanceOf(pendingUser) - balancePre, expectedClaim, 5, 'cash loss basis did not match management/performance fee ordering');
    assertEq(cdoEpoch.unclaimedFees(), carriedFees + accruedManagementFee, 'active management fees must carry forward');
    assertEq(cdoEpoch.lastEpochInterest(), 0, 'loss stop distributed active interest');
  }

  /// @notice A loss stop funds receipt fees and preserves fixed receipt interest, including a one-unit fee floor.
  /// @param tiny Whether the pending fee is exactly one underlying unit.
  /// @param minted Whether fees are paid in AA shares instead of cash.
  function testStopEpochWithDurationLossPreservesPendingFees(bool tiny, bool minted) external {
    _setFeeParams(TL_MULTISIG, 10_000, FULL_ALLOC, 0);
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(minted);
    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(10e18, 10e18);
    vm.stopPrank();
    idleCDO.depositAA(10_000 * ONE_SCALE);
    address pendingUser = makeAddr('loss-fee-floor-user');
    _depositWithUser(pendingUser, tiny ? 100 : 1_000 * ONE_SCALE, true);
    vm.prank(pendingUser);
    uint256 pendingBasis = cdoEpoch.requestWithdraw(0, address(AAtranche));
    uint256 pendingFees = cdoEpoch.pendingWithdrawFees();
    assertEq(pendingFees, tiny ? 1 : 10 * ONE_SCALE, 'wrong receipt fee floor');
    assertGt(pendingBasis, tiny ? 100 : 1_000 * ONE_SCALE, 'fixed receipt interest missing');
    _startEpochAndCheckPrices(0);
    assertGt(cdoEpoch.expectedEpochInterest(), pendingFees, 'test requires active expected interest');

    uint256 activeBasis = cdoEpoch.getContractValue() + (minted ? pendingFees : 0);
    uint256 lossAmount = 500 * ONE_SCALE;
    uint256 pendingLoss = lossAmount * pendingBasis / (activeBasis + pendingBasis);
    uint256 pendingToFund = pendingBasis - pendingLoss;
    uint256 feesBefore = underlying.balanceOf(TL_MULTISIG);
    deal(defaultUnderlying, borrower, pendingToFund + (minted ? 0 : pendingFees), true);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(initialProvidedApr, 0, 365 days, lossAmount);

    assertFalse(cdoEpoch.defaulted(), 'fee floor caused a default');
    assertEq(underlying.balanceOf(borrower), 0, 'wrong borrower funding');
    assertEq(underlying.balanceOf(TL_MULTISIG) - feesBefore, minted ? 0 : pendingFees, 'wrong cash fee');
    assertEq(AAtranche.balanceOf(TL_MULTISIG), minted ? pendingFees * ONE_TRANCHE / ONE_SCALE : 0, 'wrong fee shares');
    assertEq(cdoEpoch.getContractValue(), activeBasis - (lossAmount - pendingLoss), 'wrong active loss');
    assertEq(cdoEpoch.lastEpochInterest(), 0, 'active interest was not waived');
    assertEq(cdoEpoch.pendingWithdrawFees(), 0, 'receipt fees were not cleared');
    assertEq(cdoEpoch.epochDuration(), 365 days, 'one-unit fee was treated as close');
    uint256 balanceBefore = underlying.balanceOf(pendingUser);
    vm.prank(pendingUser);
    cdoEpoch.claimWithdrawRequest();
    assertApproxEqAbs(underlying.balanceOf(pendingUser) - balanceBefore, pendingToFund, 2, 'fixed receipt haircut is wrong');
  }

  function testStopEpochWithDurationPendingLossNeedsNoPolicySwitch() external {
    idleCDO.depositAA(20_000 * ONE_SCALE);
    uint256 requested = cdoEpoch.requestWithdraw(IERC20(AAtranche).balanceOf(address(this)) / 2, address(AAtranche));
    _startEpochAndCheckPrices(0);
    uint256 duration = cdoEpoch.epochDuration();
    uint256 lossAmount = 500 * ONE_SCALE;
    uint256 expectedClaim = _expectedLossAdjustedClaim(
      cdoEpoch.getContractValue(),
      cdoEpoch.pendingWithdrawFees(),
      cdoEpoch.pendingWithdrawFees(),
      cdoEpoch.fee(),
      cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB(),
      requested,
      lossAmount
    );
    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch());

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(initialProvidedApr, 0, duration, lossAmount);

    uint256 balancePre = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    assertApproxEqAbs(underlying.balanceOf(address(this)) - balancePre, expectedClaim, 5, 'pending claim is not pro rata');
  }

  /// @notice Mixed-tranche pending receipts share loss pro rata while active loss remains BB-first.
  function testStopEpochWithDurationMixedTranchePendingLoss() external {
    address pendingBBUser = makeAddr('mixed-tranche-pending-loss-user');
    uint256 amount = 10_000 * ONE_SCALE;

    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);

    idleCDO.depositAA(amount);
    _depositWithUser(pendingBBUser, amount, false);

    uint256 requestedAA = cdoEpoch.requestWithdraw(AAtranche.balanceOf(address(this)) / 2, address(AAtranche));
    uint256 pendingBBUserShares = BBtranche.balanceOf(pendingBBUser);
    vm.prank(pendingBBUser);
    uint256 requestedBB = cdoEpoch.requestWithdraw(pendingBBUserShares / 2, address(BBtranche));
    _startEpochAndCheckPrices(0);
    uint256 recoveryPrice;
    {
      uint256 duration = cdoEpoch.epochDuration();
      uint256 lossAmount = 500 * ONE_SCALE;
      uint256 activeBasis = cdoEpoch.getContractValue();
      uint256 pendingBasis = requestedAA + requestedBB;
      uint256 pendingLoss = lossAmount * pendingBasis / (activeBasis + pendingBasis);
      uint256 pendingToFund = pendingBasis - pendingLoss;
      uint256 activeLoss = lossAmount - pendingLoss;
      uint256 lastNAVAA = cdoEpoch.lastNAVAA();
      uint256 lastNAVBB = cdoEpoch.lastNAVBB();
      deal(defaultUnderlying, borrower, pendingToFund);

      vm.warp(cdoEpoch.epochEndDate() + 1);
      vm.prank(manager);
      cdoEpoch.stopEpochWithDuration(0, 0, duration, lossAmount);

      assertFalse(cdoEpoch.isEpochRunning(), 'successful mixed-tranche loss did not stop the epoch');
      assertEq(cdoEpoch.lastNAVAA(), lastNAVAA, 'active AA absorbed loss before BB');
      assertApproxEqAbs(cdoEpoch.lastNAVBB(), lastNAVBB - activeLoss, 2, 'active loss was not applied BB-first');

      recoveryPrice = pendingToFund * ONE_TRANCHE / pendingBasis;
    }
    {
      uint256 balancePre = underlying.balanceOf(address(this));
      cdoEpoch.claimWithdrawRequest();
      uint256 expectedClaim = requestedAA * recoveryPrice / ONE_TRANCHE;
      assertApproxEqAbs(underlying.balanceOf(address(this)) - balancePre, expectedClaim, 2, 'pending AA receipt was not haircutted pro rata');
    }
    {
      uint256 balancePre = underlying.balanceOf(pendingBBUser);
      vm.prank(pendingBBUser);
      cdoEpoch.claimWithdrawRequest();
      uint256 expectedClaim = requestedBB * recoveryPrice / ONE_TRANCHE;
      assertApproxEqAbs(underlying.balanceOf(pendingBBUser) - balancePre, expectedClaim, 2, 'pending BB receipt was not haircutted pro rata');
    }
  }

  function testStopEpochWithDurationLossDoesNotHaircutOldFundedReceipts() external {
    address oldUser = makeAddr('old-funded-user');
    address pendingUser = makeAddr('loss-pending-user');
    uint256 amount = 10_000 * ONE_SCALE;

    _depositWithUser(oldUser, amount, true);
    _depositWithUser(pendingUser, amount, true);

    uint256 oldClaim;
    vm.prank(oldUser);
    oldClaim = cdoEpoch.requestWithdraw(0, address(AAtranche));

    _startEpochAndCheckPrices(0);
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());
    assertEq(IdleCreditVault(address(strategy)).pendingWithdraws(), 0, 'old receipt should be funded');

    uint256 pendingClaim;
    vm.prank(pendingUser);
    pendingClaim = cdoEpoch.requestWithdraw(0, address(AAtranche));

    _startEpochAndCheckPrices(1);
    uint256 lossAmount = 500 * ONE_SCALE;
    uint256 expectedPendingClaim = _expectedLossAdjustedClaim(
      cdoEpoch.getContractValue(),
      cdoEpoch.pendingWithdrawFees(),
      cdoEpoch.pendingWithdrawFees(),
      cdoEpoch.fee(),
      cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB(),
      pendingClaim,
      lossAmount
    );
    uint256 duration = cdoEpoch.epochDuration();
    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch());

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(initialProvidedApr, 0, duration, lossAmount);

    uint256 oldBalPre = underlying.balanceOf(oldUser);
    vm.prank(oldUser);
    cdoEpoch.claimWithdrawRequest();
    assertEq(underlying.balanceOf(oldUser) - oldBalPre, oldClaim, 'old funded claim should stay at par');

    uint256 pendingBalPre = underlying.balanceOf(pendingUser);
    vm.prank(pendingUser);
    cdoEpoch.claimWithdrawRequest();
    assertApproxEqAbs(underlying.balanceOf(pendingUser) - pendingBalPre, expectedPendingClaim, 5, 'loss-epoch pending claim should be haircutted');
  }

  function testStopEpochWithDurationLossSkippedOnBorrowerDefault() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);
    cdoEpoch.requestWithdraw(AAtranche.balanceOf(address(this)) / 2, address(AAtranche));
    _startEpochAndCheckPrices(0);

    uint256 duration = cdoEpoch.epochDuration();
    uint256 lossAmount = 1_000 * ONE_SCALE;
    uint256 strategyBalPre = IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch));
    // borrower received epoch-start funds; clear balance to force default on repayment
    deal(defaultUnderlying, borrower, 0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(initialProvidedApr, 0, duration, lossAmount);

    _checkDefault();
    assertEq(IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch)), strategyBalPre, 'loss burn should be skipped on default');
  }

  function testStopEpochWithDurationReturnsAfterBorrowerDefaultWithZeroDuration() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);
    cdoEpoch.requestWithdraw(AAtranche.balanceOf(address(this)) / 2, address(AAtranche));
    _startEpochAndCheckPrices(0);

    uint256 durationPre = cdoEpoch.epochDuration();
    deal(defaultUnderlying, borrower, 0);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(initialProvidedApr, 0, 0, 1_000 * ONE_SCALE);

    _checkDefault();
    assertEq(cdoEpoch.epochDuration(), durationPre, 'defaulted stop should not update duration');
  }

  function testStopEpochWithDurationLossRevertsIfTooLarge() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);
    _startEpochAndCheckPrices(0);

    uint256 duration = cdoEpoch.epochDuration();
    uint256 tooLargeLoss = 20_000 * ONE_SCALE;

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(0, 0, duration, tooLargeLoss);
  }

  function testStopEpochWithDurationLossRejectsAmountAboveNetActiveBasis() external {
    uint256 amount = 10_000 * ONE_SCALE;
    uint256 managementFeeRate = 2_000;
    uint256 lowGrossInterest = 100 * ONE_SCALE;

    idleCDO.depositAA(amount);
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, managementFeeRate);

    vm.startPrank(manager);
    cdoEpoch.setEpochParams(365 days, 0);
    IdleCreditVault(address(strategy)).setAprs(initialProvidedApr, initialProvidedApr);
    cdoEpoch.startEpoch();
    vm.stopPrank();

    deal(defaultUnderlying, borrower, lowGrossInterest);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, lowGrossInterest);

    uint256 carriedFee = cdoEpoch.unclaimedFees();
    assertGt(carriedFee, 0, 'test requires a carried fee');
    _setManagementFee(0);

    vm.prank(manager);
    cdoEpoch.startEpoch();

    uint256 activeBasis = cdoEpoch.getContractValue();
    uint256 grossStrategyBalance = strategyToken.balanceOf(address(cdoEpoch));
    uint256 invalidLoss = activeBasis + 1;
    assertLe(invalidLoss, grossStrategyBalance, 'test loss should still be burnable from the gross balance');

    uint256 duration = cdoEpoch.epochDuration();
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(0, 0, duration, invalidLoss);
  }

  /// @notice Minted mode rejects a positive override and can then settle the same loss at zero interest.
  function testStopEpochWithDurationLossWithMintedInterest() external {
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    vm.prank(owner);
    IdleCreditVault(address(strategy)).setMaxApr(0);
    vm.prank(owner);
    cdoEpoch.setIsInterestMinted(true);

    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);

    uint256 amount = 10_000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    _startEpochAndCheckPrices(0);

    uint256 duration = cdoEpoch.epochDuration();
    uint256 overrideInterest = 1_000 * ONE_SCALE;
    uint256 lossAmount = 400 * ONE_SCALE;
    uint256 contractValuePre = cdoEpoch.getContractValue();
    uint256 strategyBalPre = IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch));
    uint256 priceAAPre = cdoEpoch.virtualPrice(address(AAtranche));

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.stopEpochWithDuration(0, overrideInterest, duration, lossAmount);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(0, 0, duration, lossAmount);

    uint256 contractValuePost = cdoEpoch.getContractValue();
    uint256 strategyBalPost = IERC20Detailed(address(strategy)).balanceOf(address(cdoEpoch));
    uint256 priceAAPost = cdoEpoch.virtualPrice(address(AAtranche));

    assertEq(contractValuePost, contractValuePre - lossAmount, 'contract value mismatch');
    assertEq(strategyBalPre - strategyBalPost, lossAmount, 'strategy token delta mismatch');
    assertLt(priceAAPost, priceAAPre, 'AA price should reflect only the loss');
    assertEq(cdoEpoch.defaulted(), false, 'pool should not be defaulted');
  }

  function testStopEpochWithDurationMintedFeesSharePendingReceiptLoss() external {
    _setFeeParams(TL_MULTISIG, 10_000, FULL_ALLOC, 0);
    vm.startPrank(owner);
    IdleCreditVault(address(strategy)).setMaxApr(0);
    cdoEpoch.setIsInterestMinted(true);
    vm.stopPrank();

    address pendingUser = makeAddr('minted-fee-loss-pending-user');
    _depositWithUser(pendingUser, 10_000 * ONE_SCALE, true);
    idleCDO.depositAA(10_000 * ONE_SCALE);

    vm.prank(pendingUser);
    uint256 pendingBasis = cdoEpoch.requestWithdraw(0, address(AAtranche));
    _startEpochAndCheckPrices(0);

    uint256 pendingFees = cdoEpoch.pendingWithdrawFees();
    uint256 lossAmount = 500 * ONE_SCALE;
    uint256 activeBasis = cdoEpoch.getContractValue() + cdoEpoch.unclaimedFees() + pendingFees;
    uint256 pendingLoss = lossAmount * pendingBasis / (activeBasis + pendingBasis);
    uint256 expectedClaim = pendingBasis - pendingLoss;
    uint256 duration = cdoEpoch.epochDuration();
    deal(defaultUnderlying, borrower, pendingBasis + pendingFees);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(0, 0, duration, lossAmount);

    assertGt(IERC20Detailed(address(AAtranche)).balanceOf(TL_MULTISIG), 0, 'fee shares should be minted');
    uint256 balancePre = underlying.balanceOf(pendingUser);
    vm.prank(pendingUser);
    cdoEpoch.claimWithdrawRequest();
    assertApproxEqAbs(underlying.balanceOf(pendingUser) - balancePre, expectedClaim, 5, 'pending loss should include minted fee shares in active basis');
  }

  function testStopEpochWithDurationLossWithApr0PendingWithdraws() external {
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(0, 0);

    address user1 = makeAddr('apr0-loss-user1');
    idleCDO.depositAA(10_000 * ONE_SCALE);
    _transferBurnedTrancheTokens(address(this), true);
    _depositWithUser(user1, 5_000 * ONE_SCALE, true);

    // epoch 0 with apr = 0
    _startEpochAndCheckPrices(0);
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);
    _forceLastEpochAprToZero();

    uint256 principalThis = cdoEpoch.requestWithdraw(IERC20(AAtranche).balanceOf(address(this)) / 2, address(AAtranche));
    uint256 principalUser1;
    {
      uint256 user1Bal = IERC20(AAtranche).balanceOf(user1);
      vm.prank(user1);
      principalUser1 = cdoEpoch.requestWithdraw(user1Bal / 2, address(AAtranche));
    }
    uint256 poolPrincipal = cdoEpoch.getContractValue();

    // Epoch 1: settle APR0 receipts without interest and apply their proportional loss.
    _startEpochAndCheckPrices(1);
    assertEq(cdoEpoch.isEpochRunning(), true, 'epoch should be running before stop');
    assertEq(IdleCreditVault(address(strategy)).pendingInstantWithdraws(), 0, 'pending instant should be 0');
    assertEq(IdleCreditVault(address(strategy)).unscaledApr(), 0, 'unscaledApr should be 0 for apr0 flow');
    assertEq(cdoEpoch.pendingWithdrawFees(), 0, 'pending withdraw fees should be 0 for apr0 flow');
    assertEq(cdoEpoch.defaulted(), false, 'pool should not be defaulted before stop');
    uint256 poolInterest = 0;
    uint256 lossAmount = 300 * ONE_SCALE;
    uint256 duration = cdoEpoch.epochDuration();
    deal(defaultUnderlying, borrower, poolInterest + IdleCreditVault(address(strategy)).pendingWithdraws() + 15_000 * ONE_SCALE);

    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(manager);
    cdoEpoch.stopEpochWithDuration(0, poolInterest, duration, lossAmount);

    assertEq(IdleCreditVault(address(strategy)).apr0TotalPrincipal(), 0, 'APR0 bucket was not closed');
    assertEq(cdoEpoch.lastEpochInterest(), 0, 'APR0 loss stop distributed interest');

    (uint256 expectedThisClaim, uint256 expectedUser1Claim) =
      _expectedApr0LossClaims(poolInterest, poolPrincipal, principalThis, principalUser1, cdoEpoch.fee(), lossAmount);

    uint256 balThisPre = underlying.balanceOf(address(this));
    cdoEpoch.claimWithdrawRequest();
    assertApproxEqAbs(underlying.balanceOf(address(this)) - balThisPre, expectedThisClaim, 5, 'apr0 + loss claim wrong for user this');

    uint256 balUser1Pre = underlying.balanceOf(user1);
    vm.prank(user1);
    cdoEpoch.claimWithdrawRequest();
    assertApproxEqAbs(underlying.balanceOf(user1) - balUser1Pre, expectedUser1Claim, 5, 'apr0 + loss claim wrong for user1');
  }

  function testWriteOffDeposit() external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));

    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 10000, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    cdoEpoch.setIsAYSActive(false); // we do the test only with AA so 100% of the interest shoudl go to AA
    cdoEpoch.setEpochParams(365 days, 365 days); // set this to have an epoch during 1 year and buffer of 1 year
    vm.stopPrank();

    // 10% apr (scaled to 20% when considering buffer)
    vm.startPrank(manager);
    cv.setAprs(initialProvidedApr, _scaleAprWithBuffer(initialProvidedApr));
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;
    // deposit with this contract
    uint256 depositedAA = idleCDO.depositAA(amountWei);
    _transferBurnedTrancheTokens(address(this), true);
    // transfer tranche tokens to the borrower for the writeOff
    AAtranche.transfer(borrower, depositedAA);
    // deposit with user1
    _depositWithUser(makeAddr('user1'), amountWei, true);

    // cannot writeoff if the epoch is not running
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    vm.startPrank(borrower);
    cdoEpoch.writeOffDeposit(depositedAA, address(AAtranche));
    vm.stopPrank();

    // tot tvl = 20000
    // 1 epoch interest is 10% of 20000 = 2000 + 2000 for the buffer period (this is what borrower should pay)
    // start epoch
    _startEpochAndCheckPrices(0);

    assertEq(cdoEpoch.expectedEpochInterest(), 4000 * ONE_SCALE, 'Expected interest is wrong');
    uint256 priceAAPre = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 contractValPre = cdoEpoch.getContractValue();

    // caller is not the borrower
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.writeOffDeposit(depositedAA, address(AAtranche));

    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(depositedAA, address(AAtranche));

    uint256 priceAA = cdoEpoch.virtualPrice(address(AAtranche));
    assertEq(cdoEpoch.getContractValue(), contractValPre - amountWei, 'amount should be written off');
    assertEq(priceAA, priceAAPre, 'AA price should not change after writeOffDeposit');
    assertEq(cdoEpoch.expectedEpochInterest(), 2000 * ONE_SCALE, 'Expected interest is wrong after writeOffDeposit');

    uint256 feeReceiverBalPre = IERC20Detailed(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver());
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());
    uint256 feeReceiverBalPos = IERC20Detailed(defaultUnderlying).balanceOf(cdoEpoch.feeReceiver());

    assertGt(cdoEpoch.virtualPrice(address(AAtranche)), priceAA, "Price should increase");
    assertEq(feeReceiverBalPos - feeReceiverBalPre, 200 * ONE_SCALE, 'Fee receiver should receive the 10% fee of the assets remaining');
  }

  /// @notice Start a one-year fee-bearing epoch with two equally sized positions.
  /// @param minted Whether settlement mints interest instead of collecting cash.
  /// @param withBB Whether the second position belongs to BB.
  function _startWriteOffFeeEpoch(bool minted, bool withBB) internal {
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 1_000);
    vm.startPrank(owner);
    cdoEpoch.setEpochParams(365 days, 0);
    cdoEpoch.setIsAYSActive(withBB);
    cdoEpoch.setBBDepositEnabled(withBB);
    cdoEpoch.setIsInterestMinted(minted);
    vm.stopPrank();

    _depositWithUser(borrower, 10_000 * ONE_SCALE, true);
    _transferBurnedTrancheTokens(borrower, true);
    address lender = makeAddr('write-off-fee-lender');
    _depositWithUser(lender, 10_000 * ONE_SCALE, !withBB);
    if (withBB) _transferBurnedTrancheTokens(lender, false);
    vm.prank(borrower);
    underlying.approve(address(cdoEpoch), type(uint256).max);
    vm.startPrank(manager);
    IdleCreditVault(address(strategy)).setAprs(initialProvidedApr, initialProvidedApr);
    cdoEpoch.startEpoch();
    vm.stopPrank();
  }

  /// @notice A delayed partial exit pays elapsed fees and preserves their strategy-token backing.
  function testWriteOffAccruesManagementFeeBeforeNetBurn() external {
    _startWriteOffFeeEpoch(false, false);
    vm.warp(block.timestamp + 182.5 days);

    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(5_000 * ONE_TRANCHE, address(AAtranche));

    // Half a year costs 100; the written-off quarter of the supply is worth 4,975 net.
    assertEq(cdoEpoch.unclaimedFees(), 100 * ONE_SCALE, 'elapsed management fee missing');
    assertEq(cdoEpoch.latestHarvestBlock(), block.timestamp, 'fee checkpoint not advanced');
    assertEq(cdoEpoch.priceAA(), 995_000, 'write-off used a gross tranche price');
    assertEq(cdoEpoch.lastNAVAA(), 14_925 * ONE_SCALE, 'remaining LP NAV wrong');
    assertEq(cdoEpoch.getContractValue(), 14_925 * ONE_SCALE, 'net backing wrong');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), 15_025 * ONE_SCALE, 'accrued fee backing burned');
    assertEq(AAtranche.balanceOf(borrower), 5_000 * ONE_TRANCHE, 'wrong number of shares burned');
    assertEq(cdoEpoch.expectedEpochInterest(), 1_502_500_000, 'interest reduction must use the net burn');
  }

  /// @notice Cash settlement accrues the second interval only on the surviving net position.
  function testWriteOffManagementFeeCashSettlement() external {
    _startWriteOffFeeEpoch(false, false);
    vm.warp(block.timestamp + 182.5 days);
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(5_000 * ONE_TRANCHE, address(AAtranche));
    uint256 feeBalanceBefore = underlying.balanceOf(TL_MULTISIG);
    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch(), true);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);

    // 100 accrued before exit plus 14,925 * 1% * 1/2 after exit.
    assertEq(underlying.balanceOf(TL_MULTISIG) - feeBalanceBefore, 174_625_000, 'wrong cash fee payment');
    assertEq(cdoEpoch.unclaimedFees(), 0, 'funded fees remain unpaid');
    assertEq(cdoEpoch.lastEpochInterest(), 1_327_875_000, 'wrong net interest');
    assertEq(cdoEpoch.getContractValue(), 16_352_875_000, 'remaining NAV does not reconcile');
    assertFalse(cdoEpoch.defaulted(), 'fully funded settlement defaulted');
  }

  /// @notice Minted settlement pays the same fee liability in AA shares without collecting cash.
  function testWriteOffManagementFeeMintedSettlement() external {
    _startWriteOffFeeEpoch(true, false);
    vm.warp(block.timestamp + 182.5 days);
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(5_000 * ONE_TRANCHE, address(AAtranche));
    uint256 borrowerCash = underlying.balanceOf(borrower);
    uint256 feeCash = underlying.balanceOf(TL_MULTISIG);
    uint256 feeShares = AAtranche.balanceOf(TL_MULTISIG);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);

    assertEq(underlying.balanceOf(borrower), borrowerCash, 'minted settlement collected borrower cash');
    assertEq(underlying.balanceOf(TL_MULTISIG), feeCash, 'minted fee paid as cash');
    assertEq(cdoEpoch.unclaimedFees(), 0, 'minted fees remain unpaid');
    assertEq(cdoEpoch.lastEpochInterest(), 1_327_875_000, 'minted net interest wrong');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), 16_527_500_000, 'minted backing wrong');
    uint256 issuedShares = AAtranche.balanceOf(TL_MULTISIG) - feeShares;
    assertApproxEqAbs(issuedShares * cdoEpoch.lastNAVAA() / AAtranche.totalSupply(), 174_625_000, 1, 'minted fee value wrong');
  }

  /// @notice Performance fees apply to the gain since the write-off's management-fee checkpoint.
  function testWriteOffManagementAndPerformanceFeeSettlement() external {
    _startWriteOffFeeEpoch(false, false);
    _setFeeParams(TL_MULTISIG, 10_000, FULL_ALLOC, 1_000);
    vm.warp(block.timestamp + 182.5 days);
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(5_000 * ONE_TRANCHE, address(AAtranche));
    uint256 feeBalanceBefore = underlying.balanceOf(TL_MULTISIG);
    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch(), true);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);

    // Management: 100 + 74.625. Performance: (1,502.5 - 100 - 74.625) * 10%.
    assertEq(underlying.balanceOf(TL_MULTISIG) - feeBalanceBefore, 307_412_500, 'combined fee payment wrong');
    assertEq(cdoEpoch.lastEpochInterest(), 1_195_087_500, 'combined fees produced wrong net interest');
    assertEq(cdoEpoch.getContractValue(), 16_220_087_500, 'combined fee NAV wrong');
    assertEq(cdoEpoch.unclaimedFees(), 0, 'combined fees remain unpaid');
  }

  /// @notice Donation skimming runs before the checkpoint and cannot inflate fees or the burn price.
  function testWriteOffManagementFeeIgnoresDonation() external {
    _startWriteOffFeeEpoch(false, false);
    vm.warp(block.timestamp + 182.5 days);
    uint256 feeBalanceBefore = underlying.balanceOf(TL_MULTISIG);
    deal(defaultUnderlying, address(cdoEpoch), 40 * ONE_SCALE, true);
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(5_000 * ONE_TRANCHE, address(AAtranche));

    assertEq(underlying.balanceOf(TL_MULTISIG) - feeBalanceBefore, 40 * ONE_SCALE, 'donation was not skimmed');
    assertEq(cdoEpoch.unclaimedFees(), 100 * ONE_SCALE, 'donation inflated management fee');
    assertEq(cdoEpoch.priceAA(), 995_000, 'donation inflated burn price');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), 15_025 * ONE_SCALE, 'donation changed principal burn');
  }

  /// @notice A write-off after a discounted deposit preserves all accrued fees and uses the updated NAV per share.
  function testWriteOffManagementFeeAfterMidEpochDeposit() external {
    _startWriteOffFeeEpoch(false, false);
    vm.prank(manager);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    vm.warp(block.timestamp + 90 days);
    address entrant = makeAddr('write-off-mid-epoch-entrant');
    deal(defaultUnderlying, entrant, 1_000 * ONE_SCALE, true);
    vm.startPrank(entrant);
    underlying.approve(address(cdoEpoch), 1_000 * ONE_SCALE);
    cdoEpoch.depositDuringEpoch(1_000 * ONE_SCALE, address(AAtranche));
    vm.stopPrank();

    uint256 navBefore = cdoEpoch.getContractValue();
    uint256 backingBefore = strategyToken.balanceOf(address(cdoEpoch));
    uint256 additionalFee = _calcManagementFee(navBefore, 1_000, 30 days);
    uint256 totalFee = cdoEpoch.unclaimedFees() + additionalFee;
    uint256 netPrice = (navBefore - additionalFee) * ONE_TRANCHE / AAtranche.totalSupply();
    uint256 netBurn = 5_000 * ONE_TRANCHE * (navBefore - additionalFee) / AAtranche.totalSupply();
    vm.warp(block.timestamp + 30 days);
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(5_000 * ONE_TRANCHE, address(AAtranche));

    assertEq(cdoEpoch.unclaimedFees(), totalFee, 'deposit and exit fee intervals wrong');
    assertEq(cdoEpoch.priceAA(), netPrice, 'discounted shares not reflected in burn price');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), backingBefore - netBurn, 'mid-epoch net burn wrong');
    assertEq(cdoEpoch.getContractValue(), cdoEpoch.lastNAVAA(), 'mid-epoch exit NAV not reconciled');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), cdoEpoch.lastNAVAA() + totalFee, 'mid-epoch fee backing lost');
  }

  /// @notice Every repeated write-off closes its own fee interval without charging twice in one block.
  function testWriteOffRepeatedManagementFeeCheckpoints() external {
    _startWriteOffFeeEpoch(false, false);
    vm.warp(block.timestamp + 91.25 days);
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(2_500 * ONE_TRANCHE, address(AAtranche));
    assertEq(cdoEpoch.unclaimedFees(), 50 * ONE_SCALE, 'first interval wrong');
    uint256 remainingNav = cdoEpoch.getContractValue();
    vm.warp(block.timestamp + 91.25 days);
    uint256 totalFee = 50 * ONE_SCALE + _calcManagementFee(remainingNav, 1_000, 91.25 days);
    vm.startPrank(borrower);
    cdoEpoch.writeOffDeposit(2_500 * ONE_TRANCHE, address(AAtranche));
    cdoEpoch.writeOffDeposit(2_500 * ONE_TRANCHE, address(AAtranche));
    vm.stopPrank();

    assertEq(cdoEpoch.unclaimedFees(), totalFee, 'repeated exit lost or duplicated fees');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), cdoEpoch.lastNAVAA() + totalFee, 'fee backing not conserved');
    assertEq(AAtranche.balanceOf(borrower), 2_500 * ONE_TRANCHE, 'repeated burn wrong');
  }

  /// @notice A rate-only checkpoint must also be reflected in the net price used by a later write-off.
  function testWriteOffAfterManagementFeeRateChange() external {
    _startWriteOffFeeEpoch(false, false);
    vm.warp(block.timestamp + 91.25 days);
    _setManagementFee(2_000);
    assertEq(cdoEpoch.priceAA(), ONE_SCALE, 'rate setter unexpectedly updated price');
    vm.warp(block.timestamp + 91.25 days);
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(5_000 * ONE_TRANCHE, address(AAtranche));

    // First interval: 50. Second interval: 19,950 * 2% * 1/4 = 99.75.
    assertEq(cdoEpoch.unclaimedFees(), 149_750_000, 'old and new rates not respected');
    assertEq(cdoEpoch.priceAA(), 992_512, 'previously checkpointed fees missing from burn price');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), cdoEpoch.lastNAVAA() + 149_750_000, 'old fees lost backing');
  }

  /// @notice An AA-only exit can remove all circulating LP principal while keeping fee backing intact.
  function testWriteOffAllPositionsPreservesCarriedManagementFees() external {
    _startWriteOffFeeEpoch(false, false);
    address lender = makeAddr('write-off-fee-lender');
    uint256 lenderShares = AAtranche.balanceOf(lender);
    vm.prank(lender);
    AAtranche.transfer(borrower, lenderShares);
    // Preserve the production minimum-liquidity shares when all circulating positions exit.
    vm.prank(borrower);
    AAtranche.transfer(address(1), 1_000);
    vm.warp(block.timestamp + 182.5 days);
    uint256 borrowerShares = AAtranche.balanceOf(borrower);
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(borrowerShares, address(AAtranche));

    assertEq(AAtranche.totalSupply(), 1_000, 'circulating LP shares remain');
    assertEq(cdoEpoch.getContractValue(), 1, 'only rounding dust should remain for locked shares');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), 100 * ONE_SCALE + 1, 'fee reserve was burned');
    assertEq(cdoEpoch.unclaimedFees(), 100 * ONE_SCALE, 'accrued fees waived');
    uint256 residualInterest = cdoEpoch.expectedEpochInterest();
    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch(), true);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);

    assertEq(cdoEpoch.unclaimedFees(), 100 * ONE_SCALE - residualInterest, 'unfunded fees must carry forward');
    assertEq(cdoEpoch.getContractValue(), 1 + residualInterest, 'locked-share interest not reconciled');
    assertEq(cdoEpoch.lastNAVAA(), cdoEpoch.getContractValue(), 'remaining NAV not checkpointed');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), 100 * ONE_SCALE + 1, 'carried fees are not backed');
    assertFalse(cdoEpoch.defaulted(), 'fee-only settlement defaulted');
  }

  /// @notice AA and BB burns use prices reduced by each tranche's NAV-proportional management fee.
  /// @param burnBB Whether the borrower writes off BB rather than AA.
  function testWriteOffManagementFeeWithBothTranches(bool burnBB) external {
    _startWriteOffFeeEpoch(false, true);
    if (burnBB) {
      vm.prank(makeAddr('write-off-fee-lender'));
      BBtranche.transfer(borrower, 5_000 * ONE_TRANCHE);
    }
    vm.warp(block.timestamp + 182.5 days);
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(5_000 * ONE_TRANCHE, burnBB ? address(BBtranche) : address(AAtranche));

    assertEq(cdoEpoch.unclaimedFees(), 100 * ONE_SCALE, 'mixed-tranche fees wrong');
    assertEq(cdoEpoch.priceAA(), 995_000, 'AA must pay its proportional fee');
    assertEq(cdoEpoch.priceBB(), 995_000, 'BB must pay its proportional fee');
    assertEq(cdoEpoch.lastNAVAA(), (burnBB ? 9_950 : 4_975) * ONE_SCALE, 'AA burn valuation wrong');
    assertEq(cdoEpoch.lastNAVBB(), (burnBB ? 4_975 : 9_950) * ONE_SCALE, 'BB burn valuation wrong');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB() + 100 * ONE_SCALE, 'mixed fee backing wrong');
  }

  /// @notice Proportional management expenses do not exhaust a tiny junior position or block a write-off.
  function testWriteOffManagementFeeDoesNotExhaustTinyBB() external {
    _startWriteOffFeeEpoch(false, false);
    // Total accrued fees exceed BB's NAV, but BB owes only its proportional share.
    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch(), true);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);
    vm.prank(owner);
    cdoEpoch.setBBDepositEnabled(true);
    _depositWithUser(makeAddr('small-bb'), ONE_SCALE, false);
    vm.prank(manager);
    cdoEpoch.startEpoch();
    vm.warp(block.timestamp + 30 days);
    uint256 sharesBefore = AAtranche.balanceOf(borrower);
    uint256 checkpointBefore = cdoEpoch.latestHarvestBlock();
    uint256 bbBefore = cdoEpoch.lastNAVBB();
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(ONE_TRANCHE, address(AAtranche));

    assertEq(AAtranche.balanceOf(borrower), sharesBefore - ONE_TRANCHE, 'write-off did not burn shares');
    assertGt(cdoEpoch.latestHarvestBlock(), checkpointBefore, 'fee checkpoint did not advance');
    assertGt(cdoEpoch.unclaimedFees(), bbBefore, 'test requires total fees greater than BB NAV');
    assertGt(cdoEpoch.lastNAVBB(), 0, 'proportional fee exhausted BB');
    assertLt(cdoEpoch.lastNAVBB(), bbBefore, 'BB did not pay its proportional expense');
  }

  /// @notice Management-fee conservation holds across varying rates, exit sizes, and exit timestamps.
  /// @param rate Annualized management fee in FULL_ALLOC units.
  /// @param elapsed Seconds since the opening checkpoint, including a possible late stop.
  /// @param portion Portion of the borrower position to write off in FULL_ALLOC units.
  function testFuzzWriteOffManagementFeeConservation(uint256 rate, uint256 elapsed, uint256 portion) external {
    rate = bound(rate, 0, 2_000);
    elapsed = bound(elapsed, 0, 395 days);
    portion = bound(portion, 1, FULL_ALLOC);
    _startWriteOffFeeEpoch(false, false);
    _setManagementFee(rate);
    uint256 sharesToBurn = 10_000 * ONE_TRANCHE * portion / FULL_ALLOC;
    uint256 accruedFee = _calcManagementFee(20_000 * ONE_SCALE, rate, elapsed);
    uint256 netPrice = (20_000 * ONE_SCALE - accruedFee) * ONE_TRANCHE / AAtranche.totalSupply();
    uint256 netBurn = sharesToBurn * (20_000 * ONE_SCALE - accruedFee) / AAtranche.totalSupply();
    vm.warp(block.timestamp + elapsed);
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(sharesToBurn, address(AAtranche));

    assertEq(cdoEpoch.unclaimedFees(), accruedFee, 'fee through exit wrong');
    assertEq(cdoEpoch.priceAA(), netPrice, 'net burn price wrong');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), 20_000 * ONE_SCALE - netBurn, 'wrong principal burned');
    assertEq(cdoEpoch.getContractValue(), 20_000 * ONE_SCALE - netBurn - accruedFee, 'net NAV not conserved');
    assertEq(cdoEpoch.lastNAVAA(), cdoEpoch.getContractValue(), 'saved NAV not reconciled');
    assertEq(cdoEpoch.latestHarvestBlock(), block.timestamp, 'exit checkpoint missing');

    uint256 laterFee = _calcManagementFee(cdoEpoch.getContractValue(), rate, 30 days);
    vm.warp(block.timestamp + 30 days);
    vm.prank(owner);
    cdoEpoch.updateAccounting();
    assertEq(cdoEpoch.unclaimedFees(), accruedFee + laterFee, 'post-exit fee base wrong');
  }

  /// @notice Recreate the report's skewed AA/BB book after the launch fee exemption.
  /// @param performanceFee Fee charged on withdrawal interest, in FULL_ALLOC units.
  function _prepareWriteOffFeeFloorBook(uint256 performanceFee) internal returns (address firstRequester) {
    firstRequester = makeAddr('fee-floor-first-requester');
    address secondRequester = makeAddr('fee-floor-second-requester');
    address bbProvider = makeAddr('fee-floor-bb-provider');

    _setFeeParams(TL_MULTISIG, performanceFee, FULL_ALLOC, 1000);
    vm.startPrank(owner);
    cdoEpoch.setIsAYSActive(false);
    vm.stopPrank();

    _depositWithUser(firstRequester, 5 * ONE_SCALE, true);
    _depositWithUser(secondRequester, 5 * ONE_SCALE, true);
    _depositWithUser(borrower, ONE_SCALE, false);
    _transferBurnedTrancheTokens(borrower, false);
    _depositWithUser(bbProvider, 990 * ONE_SCALE, false);
    vm.prank(borrower);
    underlying.approve(address(cdoEpoch), type(uint256).max);

    vm.prank(firstRequester);
    cdoEpoch.requestWithdraw(0, address(AAtranche));
    vm.prank(secondRequester);
    cdoEpoch.requestWithdraw(0, address(AAtranche));

    // Existing fixed receipts remain payable when the next APR drops; this
    // leaves pending fees as the only expected epoch interest.
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(1, 1);
    assertGt(cdoEpoch.pendingWithdrawFees(), 0, 'requests must book fees');
    vm.prank(owner);
    cdoEpoch.startEpoch();
    assertEq(cdoEpoch.expectedEpochInterest(), cdoEpoch.pendingWithdrawFees(), 'request adjustment must bind fee floor');
  }

  /// @notice A borrower write-off cannot consume fees reserved for pending receipts.
  function testWriteOffPreservesPendingFeeFloorWithActiveBB() external {
    address firstRequester = _prepareWriteOffFeeFloorBook(10_000);
    uint256 pendingFees = cdoEpoch.pendingWithdrawFees();
    uint256 feeBalanceBefore = underlying.balanceOf(cdoEpoch.feeReceiver());

    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(ONE_TRANCHE, address(BBtranche));
    assertEq(cdoEpoch.expectedEpochInterest(), pendingFees, 'write-off must preserve pending fees');

    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch(), true);
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(owner);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);

    assertFalse(cdoEpoch.defaulted(), 'fully paying borrower must not default');
    assertFalse(cdoEpoch.isEpochRunning(), 'epoch must settle');
    assertEq(cdoEpoch.pendingWithdrawFees(), 0, 'pending fees must clear');
    assertGe(underlying.balanceOf(cdoEpoch.feeReceiver()) - feeBalanceBefore, pendingFees, 'pending fees must be paid');

    uint256 userBalanceBefore = underlying.balanceOf(firstRequester);
    vm.prank(firstRequester);
    cdoEpoch.claimWithdrawRequest();
    assertGt(underlying.balanceOf(firstRequester), userBalanceBefore, 'receipt must be claimable');
  }

  /// @notice The same write-off must not underflow when pending fees are thin.
  function testWriteOffPreservesThinPendingFeeFloorWithActiveBB() external {
    _prepareWriteOffFeeFloorBook(0);
    uint256 pendingFees = cdoEpoch.pendingWithdrawFees();

    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(ONE_TRANCHE, address(BBtranche));
    assertEq(cdoEpoch.expectedEpochInterest(), pendingFees, 'thin fees must remain reserved');

    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch(), true);
    vm.warp(cdoEpoch.epochEndDate() + 1);
    vm.prank(owner);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);
    assertFalse(cdoEpoch.isEpochRunning(), 'thin-fee epoch must settle');
  }

  /// @notice A delayed write-off at the interest floor accrues active fees while preserving exact receipt payouts.
  function testWriteOffFeeFloorCarriesAccruedManagementFees() external {
    address firstRequester = _prepareWriteOffFeeFloorBook(10_000);
    address secondRequester = makeAddr('fee-floor-second-requester');
    IdleCreditVault credit = IdleCreditVault(address(strategy));
    uint256 firstClaim = credit.withdrawsRequests(firstRequester);
    uint256 secondClaim = credit.withdrawsRequests(secondRequester);
    uint256 pendingFees = cdoEpoch.pendingWithdrawFees();
    uint256 feeBalanceBefore = underlying.balanceOf(TL_MULTISIG);
    uint256 accruedFee = _calcManagementFee(cdoEpoch.getContractValue(), 1_000, 10 days);
    vm.warp(block.timestamp + 10 days);
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(ONE_TRANCHE, address(BBtranche));
    assertEq(cdoEpoch.unclaimedFees(), accruedFee, 'floor write-off missed elapsed fees');
    assertEq(cdoEpoch.expectedEpochInterest(), pendingFees, 'write-off consumed pending fees');
    accruedFee += _calcManagementFee(cdoEpoch.getContractValue(), 1_000, cdoEpoch.epochEndDate() - block.timestamp);

    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch(), true);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);
    assertFalse(cdoEpoch.defaulted(), 'floor settlement defaulted');
    assertEq(underlying.balanceOf(TL_MULTISIG) - feeBalanceBefore, pendingFees, 'receipt fees not paid exactly');
    assertEq(cdoEpoch.unclaimedFees(), accruedFee, 'unfunded active fees must carry forward');
    assertEq(cdoEpoch.pendingWithdrawFees(), 0, 'settled receipt fees remain pending');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), cdoEpoch.getContractValue() + accruedFee, 'carried fees lost backing');

    uint256 balanceBefore = underlying.balanceOf(firstRequester);
    vm.prank(firstRequester);
    cdoEpoch.claimWithdrawRequest();
    assertEq(underlying.balanceOf(firstRequester) - balanceBefore, firstClaim, 'first receipt payout changed');
    balanceBefore = underlying.balanceOf(secondRequester);
    vm.prank(secondRequester);
    cdoEpoch.claimWithdrawRequest();
    assertEq(underlying.balanceOf(secondRequester) - balanceBefore, secondClaim, 'second receipt payout changed');
  }

  function testWriteOffDepositMultipleTranchesSeniorRedeem() external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));

    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    // set isAYSActive to true
    vm.store(address(cdoEpoch), bytes32(CDO_SLOT_IS_AYS_ACTIVE), bytes32(uint256(1)));
    // set this to have an epoch during 1 year and buffer of 1 year
    cdoEpoch.setEpochParams(365 days, 365 days); 
    vm.stopPrank();

    // 10% apr (scaled to 20% when considering buffer)
    vm.startPrank(manager);
    cv.setAprs(initialProvidedApr, _scaleAprWithBuffer(initialProvidedApr));
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;

    // deposit with this contract
    uint256 depositedAA = idleCDO.depositAA(amountWei);
    _transferBurnedTrancheTokens(address(this), true);
    // transfer tranche tokens to the borrower for the writeOff
    AAtranche.transfer(borrower, depositedAA);
    // deposit with user1 to Junior tranche
    address user1 = makeAddr('user1');
    _depositWithUser(user1, amountWei, false);
    _transferBurnedTrancheTokens(user1, false);

    // tot tvl = 20000
    // 1 epoch interest is 10% of 20000 = 2000 + 2000 for the buffer period (this is what borrower should pay)
    // start epoch
    _startEpochAndCheckPrices(0);
    // Given that
    // 25% of the interest should go to AA so 1000 to AA = interestForOverUnderPerformance is +1000
    // 75% of the interest should go to BB so 3000 to BB = interestForOverUnderPerformance is -1000

    assertEq(cdoEpoch.expectedEpochInterest(), 4000 * ONE_SCALE, 'Expected interest is wrong');
    uint256 priceAAPre = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 priceBBPre = cdoEpoch.virtualPrice(address(BBtranche));
    uint256 contractValPre = cdoEpoch.getContractValue();

    // we write off half of the AA deposit so 500 interest
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(depositedAA / 2, address(AAtranche));

    uint256 priceAA = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 priceBB = cdoEpoch.virtualPrice(address(BBtranche));

    assertEq(priceAA, priceAAPre, 'AA price should not change after writeOffDeposit');
    assertEq(priceBB, priceBBPre, 'BB price should not change after writeOffDeposit');
    assertEq(cdoEpoch.getContractValue(), contractValPre - amountWei / 2, 'amount should be written off');
    assertEq(cdoEpoch.expectedEpochInterest(), 3000 * ONE_SCALE, 'Expected interest is wrong after writeOffDeposit');
    uint256 aprSplitRatio = cdoEpoch.trancheAPRSplitRatio();
    assertEq(aprSplitRatio, 16666, 'apr split ratio is wrong');
    // so ~500 will go to AA and ~2500 will go to BB

    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    assertApproxEqAbs(cdoEpoch.virtualPrice(address(AAtranche)), 1100000, 5, "Price AA should is not ~1.1");
    assertApproxEqAbs(cdoEpoch.virtualPrice(address(BBtranche)), 1250000, 5, "Price BB should is not ~1.25");
  }

  function testWriteOffDepositMultipleTranchesJuniorRedeem() external {
    IdleCreditVault cv = IdleCreditVault(address(strategy));

    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee());
    // set isAYSActive to true
    vm.store(address(cdoEpoch), bytes32(CDO_SLOT_IS_AYS_ACTIVE), bytes32(uint256(1)));
    // set this to have an epoch during 1 year and buffer of 1 year
    cdoEpoch.setEpochParams(365 days, 365 days); 
    vm.stopPrank();

    // 10% apr (scaled to 20% when considering buffer)
    vm.startPrank(manager);
    cv.setAprs(initialProvidedApr, _scaleAprWithBuffer(initialProvidedApr));
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;

    // deposit with this contract
    idleCDO.depositAA(amountWei);
    _transferBurnedTrancheTokens(address(this), true);
    // deposit with user1 to Junior tranche
    address user1 = makeAddr('user1');
    _depositWithUser(user1, amountWei, false);
    _transferBurnedTrancheTokens(user1, false);
    uint256 depositedBB = BBtranche.balanceOf(user1);
    // transfer tranche tokens to the borrower for the writeOff
    vm.prank(user1);
    BBtranche.transfer(borrower, depositedBB);

    // tot tvl = 20000
    // 1 epoch interest is 10% of 20000 = 2000 + 2000 for the buffer period (this is what borrower should pay)
    // start epoch
    _startEpochAndCheckPrices(0);
    // Given that
    // 25% of the interest should go to AA so 1000 to AA = interestForOverUnderPerformance is +1000
    // 75% of the interest should go to BB so 3000 to BB = interestForOverUnderPerformance is -1000

    assertEq(cdoEpoch.expectedEpochInterest(), 4000 * ONE_SCALE, 'Expected interest is wrong');
    uint256 priceAAPre = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 priceBBPre = cdoEpoch.virtualPrice(address(BBtranche));
    uint256 contractValPre = cdoEpoch.getContractValue();

    // we write off half of the BB deposit so 5000 + interest
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(depositedBB / 2, address(BBtranche));

    uint256 priceAA = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 priceBB = cdoEpoch.virtualPrice(address(BBtranche));

    assertEq(priceAA, priceAAPre, 'AA price should not change after writeOffDeposit');
    assertEq(priceBB, priceBBPre, 'BB price should not change after writeOffDeposit');
    assertEq(cdoEpoch.getContractValue(), contractValPre - amountWei / 2, 'amount should be written off');
    assertEq(cdoEpoch.expectedEpochInterest(), 3000 * ONE_SCALE, 'Expected interest is wrong after writeOffDeposit');
    uint256 aprSplitRatio = cdoEpoch.trancheAPRSplitRatio();
    // so we have 10000 AA and 5000 BB -> AA TVL ratio 10000 / (10000 + 5000) = 66666
    // so apr split ratio is 66666 * 66666 / 100000 = 44443
    assertEq(aprSplitRatio, 44443, 'apr split ratio is wrong');
    // so 3000 * 44443 / 100000 = 1333.29 will go to AA and 3000 - 1333.29 = 1666.71 will go to BB
    
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    assertApproxEqAbs(cdoEpoch.virtualPrice(address(AAtranche)), 1133330, 1, "Price AA is not correct");
    // tot BB tvl will be 5000 + 1666.71 = 6666.71 with 5000 shares so price is ~1.333342
    assertApproxEqAbs(cdoEpoch.virtualPrice(address(BBtranche)), 1333342, 1, "Price BB is not correct");
  }

  function testRequestWithdrawNormalOnlyAA() external {
    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    // epoch 1 year and not buffer to simply accounting
    cdoEpoch.setEpochParams(365 days, 0); 
    vm.stopPrank();
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    // 10% apr
    vm.startPrank(manager);
    cv.setAprs(initialProvidedApr, _scaleAprWithBuffer(initialProvidedApr));
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;

    // AARatio 50%, 5000 deposit each
    uint256 mintedAA = idleCDO.depositAA(amountWei / 2);
    uint256 mintedBB = idleCDO.depositBB(amountWei / 2);
    _transferBurnedTrancheTokens(address(this), true);
    _transferBurnedTrancheTokens(address(this), false);

    // 1 epoch interest is 10% of 10000 = 1000 (this is what borrower should pay)
    // 25% of the interest goes to AA because of the adaptive yield split so 250 to AA
    // 75% of the interest goes to BB so 750 to BB

    // request max withdraw (returned value is amount + net interest for next epoch)
    uint256 requestedAA1 = cdoEpoch.requestWithdraw(mintedAA, address(AAtranche));
    assertEq(requestedAA1, 5250 * ONE_SCALE, 'first requested amount for AA is wrong');

    // start epoch
    _startEpochAndCheckPrices(0);

    assertEq(cdoEpoch.expectedEpochInterest(), 750 * ONE_SCALE, 'Expected interest is wrong');
    assertEq(cv.pendingWithdraws(), 5250 * ONE_SCALE, 'Expected interest is wrong');

    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    uint256 requestedBB1 = cdoEpoch.requestWithdraw(mintedBB, address(BBtranche));
    // 5750 + 10% of the next epoch
    assertEq(requestedBB1, 6325 * ONE_SCALE, 'requested amount for BB is wrong');
  }

  function testRequestWithdrawNormalOnlyAAWithBuffer() external {
    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    // epoch 1 year and not buffer to simply accounting
    cdoEpoch.setEpochParams(365 days, 365 days); 
    vm.stopPrank();
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    // 10% apr
    vm.startPrank(manager);
    cv.setAprs(initialProvidedApr, _scaleAprWithBuffer(initialProvidedApr));
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;

    // AARatio 50%, 5000 deposit each
    uint256 mintedAA = idleCDO.depositAA(amountWei / 2);
    uint256 mintedBB = idleCDO.depositBB(amountWei / 2);
    _transferBurnedTrancheTokens(address(this), true);
    _transferBurnedTrancheTokens(address(this), false);

    // 1 epoch interest is 10% of 10000 = 1000 + 500 for the buffer = tot 1500 (this is what borrower should 
    // pay, 500 for the buffer because of the redeem request that will be done now)
    // 25% of the interest goes to AA because of the adaptive yield split so 250 to AA and they don't get the buffer interest
    // they also do not give the overperformance to BB for the buffer
    // 75% of the interest goes to BB so 500 + 500 (base + buffer) + 250 of the overperformance

    // request max withdraw (returned value is amount + net interest for next epoch)
    uint256 requestedAA1 = cdoEpoch.requestWithdraw(mintedAA, address(AAtranche));
    assertEq(requestedAA1, 5250 * ONE_SCALE, 'first requested amount for AA is wrong');

    // start epoch
    _startEpochAndCheckPrices(0);

    assertEq(cdoEpoch.expectedEpochInterest(), 1250 * ONE_SCALE, 'Expected interest is wrong');
    assertEq(cv.pendingWithdraws(), 5250 * ONE_SCALE, 'Expected interest is wrong');

    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    uint256 requestedBB1 = cdoEpoch.requestWithdraw(mintedBB, address(BBtranche));
    // 6250 + 10% of the next epoch
    assertEq(requestedBB1, 6875 * ONE_SCALE, 'requested amount for BB is wrong');
  }

 function testRequestWithdrawNormalMultipleAA() external {
    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    // epoch 1 year and not buffer to simply accounting
    cdoEpoch.setEpochParams(365 days, 0); 
    vm.stopPrank();
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    // 10% apr
    vm.startPrank(manager);
    cv.setAprs(initialProvidedApr, _scaleAprWithBuffer(initialProvidedApr));
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;

    // AARatio 50%, 5000 deposit each
    uint256 mintedAA = idleCDO.depositAA(amountWei / 2);
    idleCDO.depositBB(amountWei / 2);
    _transferBurnedTrancheTokens(address(this), true);
    _transferBurnedTrancheTokens(address(this), false);

    // deposit 10000 in AA
    address userAA = makeAddr('userAA');
    _depositWithUser(userAA, amountWei, true);

    // we have 15000 AA and 5000 BB -> tvl ratio is 15000 * FULL_ALLOC / 20000 = 75000
    // 1 epoch interest is 10% of 20000 = 2000 (this is what borrower should pay)
    // tranche apr split ratio is tvl ratio * tvl ratio / FULL_ALLOC = 56250
    // 56.25% of the interest goes to AA because of the adaptive yield split so 2000 * 56.25% = 1125
    // 43.75% of the interest goes to BB so 875 to BB

    // request max withdraw (returned value is amount + net interest for next epoch)
    uint256 requestedAA1 = cdoEpoch.requestWithdraw(mintedAA, address(AAtranche));
    assertEq(requestedAA1, (5000 + 1125 / 3) * ONE_SCALE, 'first requested amount for AA is wrong');

    // start epoch
    _startEpochAndCheckPrices(0);

    assertEq(cdoEpoch.expectedEpochInterest(), (875 + 1125 / 3 * 2) * ONE_SCALE, 'Expected interest is wrong');
    assertEq(cv.pendingWithdraws(), (5000 + 1125 / 3) * ONE_SCALE, 'pendingWithdraws is wrong');

    // after the request redeem the tvl ratio and apr ratio change we now have
    // 10000 AA and 5000 BB -> tvl ratio is 10000 * FULL_ALLOC / 15000 = 66666
    // interest is 1125 / 3 * 2 + 875 = 1625
    // tranche apr split ratio is tvl ratio * tvl ratio / FULL_ALLOC = 44443
    // 44.443% to AA so 1625 * 44.443% = 722.19
    // 55.557% to BB so 1625 * 55.557% = 902.80
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    uint256 priceAA = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 priceBB = cdoEpoch.virtualPrice(address(BBtranche));

    // everything is multiplied by 100 so we can use 2 decimals (ie 722.19 becomes 72219)
    assertEq(priceAA, (1000000 + 72219) * ONE_SCALE / 1000000, 'AA price after stop epoch is wrong');
    assertEq(priceBB, (500000 + 90280) * ONE_SCALE / 500000, 'BB price after stop epoch is wrong');
  }

  function testRequestWithdrawNormalOnlyBB() external {
    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    // epoch 1 year and not buffer to simply accounting
    cdoEpoch.setEpochParams(365 days, 0); 
    vm.stopPrank();
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    // 10% apr
    vm.startPrank(manager);
    cv.setAprs(initialProvidedApr, _scaleAprWithBuffer(initialProvidedApr));
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;

    // AARatio 50%, 5000 deposit each
    uint256 mintedAA = idleCDO.depositAA(amountWei / 2);
    uint256 mintedBB = idleCDO.depositBB(amountWei / 2);
    _transferBurnedTrancheTokens(address(this), true);
    _transferBurnedTrancheTokens(address(this), false);

    // 1 epoch interest is 10% of 10000 = 1000 (this is what borrower should pay)
    // 25% of the interest goes to AA because of the adaptive yield split so 250 to AA
    // 75% of the interest goes to BB so 750 to BB

    // request max withdraw (returned value is amount + net interest for next epoch)
    uint256 requestedBB1 = cdoEpoch.requestWithdraw(mintedBB, address(BBtranche));
    assertEq(requestedBB1, 5750 * ONE_SCALE, 'first requested amount for BB is wrong');

    // start epoch
    _startEpochAndCheckPrices(0);

    assertEq(cdoEpoch.expectedEpochInterest(), 250 * ONE_SCALE, 'Expected interest is wrong');
    assertEq(cv.pendingWithdraws(), 5750 * ONE_SCALE, 'Expected interest is wrong');

    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    uint256 requestedAA1 = cdoEpoch.requestWithdraw(mintedAA, address(AAtranche));
    // 5250 + 10% of the next epoch
    assertEq(requestedAA1, 5775 * ONE_SCALE, 'requested amount for AA is wrong');
  }

  function testRequestWithdrawNormalOnlyBBWithBuffer() external {
    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    // epoch 1 year and not buffer to simply accounting
    cdoEpoch.setEpochParams(365 days, 365 days); 
    vm.stopPrank();
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    // 10% apr
    vm.startPrank(manager);
    cv.setAprs(initialProvidedApr, _scaleAprWithBuffer(initialProvidedApr));
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;

    // AARatio 50%, 5000 deposit each
    uint256 mintedAA = idleCDO.depositAA(amountWei / 2);
    uint256 mintedBB = idleCDO.depositBB(amountWei / 2);
    _transferBurnedTrancheTokens(address(this), true);
    _transferBurnedTrancheTokens(address(this), false);

    // 1 epoch interest is 10% of 10000 = 1000 + 500 for the buffer = tot 1500 (this is what borrower should 
    // pay, 500 for the buffer because of the redeem request that will be done now)
    // 25% of the interest goes to AA because of the adaptive yield split so 250 + 500 to AA for the buffer (there won't be any more BB)
    // 75% of the interest goes to BB so 500 basic interest + 250 (overperformance from the AA from the base interest)
    // they also do not give the overperformance to BB for the buffer

    // request max withdraw (returned value is amount + net interest for next epoch)
    uint256 requestedBB1 = cdoEpoch.requestWithdraw(mintedBB, address(BBtranche));
    assertEq(requestedBB1, 5750 * ONE_SCALE, 'first requested amount for BB is wrong');

    // start epoch
    _startEpochAndCheckPrices(0);

    assertEq(cdoEpoch.expectedEpochInterest(), 750 * ONE_SCALE, 'Expected interest is wrong');
    assertEq(cv.pendingWithdraws(), 5750 * ONE_SCALE, 'Expected interest is wrong');

    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    uint256 requestedAA1 = cdoEpoch.requestWithdraw(mintedAA, address(AAtranche));
    // 5750 + 10% of the next epoch
    assertEq(requestedAA1, 6325 * ONE_SCALE, 'requested amount for AA is wrong');
  }

 function testRequestWithdrawNormalMultipleBB() external {
    vm.startPrank(owner);
    cdoEpoch.setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, cdoEpoch.managementFee()); // 10%
    // epoch 1 year and not buffer to simply accounting
    cdoEpoch.setEpochParams(365 days, 0); 
    vm.stopPrank();
    IdleCreditVault cv = IdleCreditVault(address(strategy));
    // 10% apr
    vm.startPrank(manager);
    cv.setAprs(initialProvidedApr, _scaleAprWithBuffer(initialProvidedApr));
    vm.stopPrank();

    uint256 amountWei = 10000 * ONE_SCALE;

    // 10000 deposit AA each
    idleCDO.depositAA(amountWei);
    // 5000 deposit BB each
    uint256 mintedBB = idleCDO.depositBB(amountWei / 2);
    _transferBurnedTrancheTokens(address(this), true);
    _transferBurnedTrancheTokens(address(this), false);

    // deposit 5000 in BB
    address userBB = makeAddr('userBB');
    _depositWithUser(userBB, amountWei / 2, false);

    // we have 10000 AA and 10000 BB -> tvl ratio is 10000 * FULL_ALLOC / 20000 = 50000
    // 1 epoch interest is 10% of 20000 = 2000 (this is what borrower should pay)
    // tranche apr split ratio is min ratio * tvl ratio / FULL_ALLOC = 50000 * 50000 / 100000 = 25000
    // 25% of the interest goes to AA because of the adaptive yield split so 2000 * 25% = 500
    // 75% of the interest goes to BB so 1500

    // request max withdraw (returned value is amount + net interest for next epoch)
    uint256 requestedBB1 = cdoEpoch.requestWithdraw(mintedBB, address(BBtranche));
    assertEq(requestedBB1, (5000 + 1500 / 2) * ONE_SCALE, 'first requested amount for BB is wrong');

    // start epoch
    _startEpochAndCheckPrices(0);

    assertEq(cdoEpoch.expectedEpochInterest(), (500 + 1500 / 2) * ONE_SCALE, 'Expected interest is wrong');
    assertEq(cv.pendingWithdraws(), (5000 + 1500 / 2) * ONE_SCALE, 'pendingWithdraws is wrong');

    // after the request redeem the tvl ratio and apr ratio change we now have
    // 10000 AA and 5000 BB -> tvl ratio is 10000 * FULL_ALLOC / 15000 = 66666
    // interest is 1500 / 2 + 500 = 1250
    // tranche apr split ratio is tvl ratio * tvl ratio / FULL_ALLOC = 44443
    // 44.443% to AA so 1250 * 44.443% = 555.5375
    // 55.557% to BB so 1250 * 55.557% = 694.4625
    _stopEpochAndCheckPrices(0, initialProvidedApr, _expectedFundsEndEpoch());

    uint256 priceAA = cdoEpoch.virtualPrice(address(AAtranche));
    uint256 priceBB = cdoEpoch.virtualPrice(address(BBtranche));

    // everything is multiplied by 100 so we can use 2 decimals (ie 555.53 becomes 55553)
    assertEq(priceAA, (1000000 + 55553) * ONE_SCALE / 1000000, 'AA price after stop epoch is wrong');
    assertEq(priceBB, (500000 + 69446) * ONE_SCALE / 500000, 'BB price after stop epoch is wrong');
  }

  /// @notice AYS repricing cannot promise more receipt and active interest than the borrower APR funds.
  function testFixedAprWithdrawOrderCannotWrapExpectedInterest() external {
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 0);
    vm.prank(owner);
    cdoEpoch.setEpochParams(365 days, 0);
    vm.prank(manager);
    IdleCreditVault(address(strategy)).setAprs(initialProvidedApr, initialProvidedApr);

    uint256 amount = 10_000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    idleCDO.depositBB(amount);
    address aaUser = makeAddr('fixed-order-aa');
    assertTrue(AAtranche.transfer(aaUser, AAtranche.balanceOf(address(this))), 'AA transfer failed');

    for (uint256 i = 0; i < 3; i++) {
      uint256 bbBalance = BBtranche.balanceOf(address(this));
      cdoEpoch.requestWithdraw(bbBalance * 9 / 10, address(BBtranche));
    }
    for (uint256 i = 0; i < 3; i++) {
      uint256 aaBalance = AAtranche.balanceOf(aaUser);
      vm.prank(aaUser);
      cdoEpoch.requestWithdraw(aaBalance * 9 / 10, address(AAtranche));
    }

    vm.prank(manager);
    cdoEpoch.startEpoch();

    assertFalse(cdoEpoch.defaulted(), 'healthy borrower should not default');
    uint256 activePrincipal = cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB();
    uint256 pendingPrincipal = 2 * amount - activePrincipal;
    uint256 pendingInterest = IdleCreditVault(address(strategy)).pendingWithdraws() - pendingPrincipal;
    assertLe(pendingInterest + cdoEpoch.expectedEpochInterest(), 2_000 * ONE_SCALE, 'borrower interest exceeds fixed APR');
    assertLe(_expectedFundsEndEpoch(), 2 * amount + 2_000 * ONE_SCALE, 'borrower cash due exceeds principal plus APR');

    deal(defaultUnderlying, borrower, 2 * amount + 2_000 * ONE_SCALE, true);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(0, 0);
    assertFalse(cdoEpoch.defaulted(), 'funded borrower should settle');
  }

  /// @notice A deposit after a fixed receipt adds its own interest without reopening spent interest.
  function testFixedAprRequestsAfterBufferDepositStayWithinBorrowerApr() external {
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 0);
    uint256 amount = 10_000 * ONE_SCALE;
    idleCDO.depositAA(amount);
    idleCDO.depositBB(amount);

    cdoEpoch.requestWithdraw(BBtranche.balanceOf(address(this)) * 9 / 10, address(BBtranche));
    vm.roll(block.number + 1);
    idleCDO.depositAA(1_000 * ONE_SCALE);
    for (uint256 i = 0; i < 2; i++) {
      cdoEpoch.requestWithdraw(BBtranche.balanceOf(address(this)) * 9 / 10, address(BBtranche));
      cdoEpoch.requestWithdraw(AAtranche.balanceOf(address(this)) * 9 / 10, address(AAtranche));
    }

    vm.prank(manager);
    cdoEpoch.startEpoch();

    uint256 principal = 2 * amount + 1_000 * ONE_SCALE;
    uint256 activePrincipal = cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB();
    uint256 pendingPrincipal = principal - activePrincipal;
    uint256 pendingInterest = IdleCreditVault(address(strategy)).pendingWithdraws() - pendingPrincipal;
    // Only active principal earns buffer interest. Both groups earn epoch interest.
    uint256 principalTime = principal * cdoEpoch.epochDuration() + activePrincipal * cdoEpoch.bufferPeriod();
    uint256 budget = principalTime * initialProvidedApr / (100 * ONE_TRANCHE * 365 days);
    // Five requests each round the scaled interest, then round again when removing the buffer.
    assertApproxEqAbs(pendingInterest + cdoEpoch.expectedEpochInterest(), budget, 12, 'epoch interest did not reconcile');
  }

  /// @notice An APR-zero receipt records principal even when the fixed-APR ledger has interest left.
  function testApr0RequestAfterFixedAprReceiptRecordsOnlyPrincipal() external {
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 0);
    idleCDO.depositAA(10_000 * ONE_SCALE);
    idleCDO.depositBB(10_000 * ONE_SCALE);

    // At equal NAV, AYS gives AA less than its principal-based share of interest.
    uint256 fixedReceipt = cdoEpoch.requestWithdraw(AAtranche.balanceOf(address(this)) / 2, address(AAtranche));
    IdleCreditVault credit = IdleCreditVault(address(strategy));
    vm.prank(manager);
    credit.setAprs(0, 0);

    uint256 principal = _navForShares(address(BBtranche), BBtranche.balanceOf(address(this)));
    assertEq(cdoEpoch.maxWithdrawable(address(this), address(BBtranche)), principal, 'APR-zero preview includes interest');
    assertEq(cdoEpoch.requestWithdraw(0, address(BBtranche)), principal, 'APR-zero receipt includes interest');
    assertEq(credit.apr0TotalPrincipal(), principal, 'APR-zero principal includes interest');
    assertEq(credit.withdrawsRequests(address(this)), fixedReceipt, 'fixed receipt changed after APR update');
  }

  /// @notice An uninitialized BB tranche reports zero APR when AA owns the entire vault.
  function testGetAprWithOnlyAAHasZeroBBApr() external {
    idleCDO.depositAA(10_000 * ONE_SCALE);

    assertEq(idleCDO.getApr(address(AAtranche)), IdleCreditVault(address(strategy)).getApr(), 'AA APR is wrong');
    assertEq(idleCDO.getApr(address(BBtranche)), 0, 'empty BB tranche should have zero APR');
  }

  /// @notice Price a permitted mid-epoch entry using real token transfers and share minting.
  function _writeOffTestEntry(address entrant, uint256 amount) internal {
    deal(defaultUnderlying, entrant, amount, true);
    vm.startPrank(entrant);
    underlying.approve(address(cdoEpoch), amount);
    cdoEpoch.depositDuringEpoch(amount, address(AAtranche));
    vm.stopPrank();
  }

  /// @notice Settle the actual borrower liability and return the remaining lender's exact NAV entitlement.
  function _settleWriteOffLender() internal returns (uint256) {
    deal(defaultUnderlying, borrower, _expectedFundsEndEpoch(), true);
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);
    assertFalse(cdoEpoch.defaulted(), 'funded write-off settlement defaulted');
    return AAtranche.balanceOf(makeAddr('write-off-fee-lender')) * cdoEpoch.lastNAVAA() / AAtranche.totalSupply();
  }

  /// @notice Late entries cannot make a subsequent write-off reduce the remaining lender's settlement value.
  /// @param entryDay Entry timing within a one-year epoch.
  /// @param amount Entrant principal, including entries larger than the initial vault.
  /// @param burnBps Portion of the borrower's position retired.
  /// @param mgmt Annual management fee, including zero.
  /// @param performance Performance fee on net gains, including zero.
  /// @param minted Whether fees and interest settle through minted accounting.
  function testWriteOffMidEpochSettlementFuzz(uint256 entryDay, uint256 amount, uint256 burnBps, uint256 mgmt, uint256 performance, bool minted) public {
    entryDay = bound(entryDay, 1, 360);
    amount = bound(amount, ONE_SCALE, 1_000_000 * ONE_SCALE);
    burnBps = bound(burnBps, 1, 10_000);
    mgmt = bound(mgmt, 0, 2_000);
    performance = bound(performance, 0, 20_000);
    _startWriteOffFeeEpoch(minted, false);
    _setFeeParams(TL_MULTISIG, performance, FULL_ALLOC, mgmt);
    vm.prank(manager);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    vm.warp(block.timestamp + entryDay * 1 days);
    _writeOffTestEntry(makeAddr('proration-entrant'), amount);
    vm.warp(block.timestamp + 1 days);
    _writeOffTestEntry(makeAddr('proration-entrant-two'), amount / 3);
    vm.warp(block.timestamp + 1 days);
    // Equal fee checkpoints in both worlds isolate write-off economics from fee compounding.
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(0, address(AAtranche));
    uint256 snap = vm.snapshot();
    uint256 baseline = _settleWriteOffLender();
    vm.revertTo(snap);
    uint256 shares = AAtranche.balanceOf(borrower) * burnBps / 10_000;
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(shares, address(AAtranche));
    uint256 actual = _settleWriteOffLender();
    assertGe(actual + 5, baseline, 'discounted entry subsidized borrower from remaining lender');
    if (mgmt == 0) assertApproxEqAbs(actual, baseline, 5, 'fee-free ending entitlement changed');
  }

  /// @notice Same-block partial write-offs have the same settled economics as one combined write-off.
  function testWriteOffMidEpochRepeatedBurns() external {
    _startWriteOffFeeEpoch(false, false);
    vm.prank(manager);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    vm.warp(block.timestamp + 180 days);
    _writeOffTestEntry(makeAddr('repeat-entrant'), 30_000 * ONE_SCALE);
    vm.warp(block.timestamp + 1 days);
    uint256 snap = vm.snapshot();
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(9_000 * ONE_TRANCHE, address(AAtranche));
    uint256 combined = _settleWriteOffLender();
    vm.revertTo(snap);
    vm.startPrank(borrower);
    for (uint256 i; i < 9; i++) cdoEpoch.writeOffDeposit(1_000 * ONE_TRANCHE, address(AAtranche));
    vm.stopPrank();
    assertApproxEqAbs(_settleWriteOffLender(), combined, 10, 'split write-offs changed settlement');
  }

  /// @notice Deposits remain usable after a write-off, including shares acquired from a late entrant.
  function testWriteOffMidEpochAlternatingEntriesAndExits() external {
    _startWriteOffFeeEpoch(false, false);
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 0);
    vm.prank(manager);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    uint256 snap = vm.snapshot();
    uint256 baseline = _settleWriteOffLender();
    vm.revertTo(snap);
    address entrant = makeAddr('alternating-entrant');
    for (uint256 i; i < 3; i++) {
      vm.warp(block.timestamp + 90 days);
      _writeOffTestEntry(entrant, (i + 1) * 10_000 * ONE_SCALE);
      // Model an ordinary escrow acquisition: the borrower retires newly acquired fungible AA.
      uint256 shares = AAtranche.balanceOf(entrant);
      vm.prank(entrant);
      AAtranche.transfer(borrower, shares);
      vm.prank(borrower);
      cdoEpoch.writeOffDeposit(shares, address(AAtranche));
    }
    assertApproxEqAbs(_settleWriteOffLender(), baseline, 5, 'alternating entries and exits diluted lender');
  }

  /// @notice An empty fee-free book allows a zero write-off without dividing by its zero principal.
  function testWriteOffMidEpochEmptyBook() external {
    _startWriteOffFeeEpoch(false, false);
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 0);
    address lender = makeAddr('write-off-fee-lender');
    uint256 shares = AAtranche.balanceOf(lender);
    vm.prank(lender);
    AAtranche.transfer(borrower, shares);
    shares = AAtranche.balanceOf(borrower);
    vm.startPrank(borrower);
    cdoEpoch.writeOffDeposit(shares, address(AAtranche));
    cdoEpoch.writeOffDeposit(0, address(AAtranche));
    vm.stopPrank();
    assertEq(cdoEpoch.expectedEpochInterest(), 0, 'empty book retained active interest');
    assertEq(cdoEpoch.lastNAVAA(), 0, 'empty book retained NAV');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), 0, 'empty book retained principal');
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(initialProvidedApr, 0);
    assertFalse(cdoEpoch.defaulted(), 'empty book settlement defaulted');
  }

  /// @notice The legacy fee-floor guard still handles a saved expected amount below pending receipt fees.
  function testWriteOffPreservesFeeFloorWhenExpectedInterestIsLower() external {
    _startWriteOffFeeEpoch(false, false);
    stdstore.target(address(cdoEpoch)).sig(cdoEpoch.expectedEpochInterest.selector).checked_write(uint256(0));
    stdstore.target(address(cdoEpoch)).sig(cdoEpoch.pendingWithdrawFees.selector).checked_write(uint256(ONE_SCALE));
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(ONE_TRANCHE, address(AAtranche));
    assertEq(cdoEpoch.expectedEpochInterest(), ONE_SCALE, 'legacy fee floor not preserved');
  }

  /// @notice Old fee reserves are excluded from the new epoch's interest base and reset at the next start.
  function testWriteOffCarriedFeesAndNextEpochReset() external {
    uint256 targetApr = initialProvidedApr;
    initialProvidedApr = 0;
    _startWriteOffFeeEpoch(false, false);
    initialProvidedApr = targetApr;
    vm.warp(cdoEpoch.epochEndDate());
    vm.prank(manager);
    cdoEpoch.stopEpoch(targetApr, 0);
    assertGt(cdoEpoch.unclaimedFees(), 0, 'fee reserve did not carry');
    vm.prank(manager);
    cdoEpoch.startEpoch();
    uint256 expectedBefore = cdoEpoch.expectedEpochInterest();
    vm.warp(block.timestamp + 182.5 days);
    uint256 backingBefore = strategyToken.balanceOf(address(cdoEpoch));
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(5_000 * ONE_TRANCHE, address(AAtranche));
    uint256 burned = backingBefore - strategyToken.balanceOf(address(cdoEpoch));
    assertApproxEqAbs(expectedBefore - cdoEpoch.expectedEpochInterest(), burned / 10, 1, 'old fee reserve diluted interest relief');
    _settleWriteOffLender();
    assertEq(cdoEpoch.unclaimedFees(), 0, 'funded fees did not clear');
    vm.prank(manager);
    cdoEpoch.startEpoch();
    expectedBefore = cdoEpoch.expectedEpochInterest();
    backingBefore = strategyToken.balanceOf(address(cdoEpoch));
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(1_000 * ONE_TRANCHE, address(AAtranche));
    burned = backingBefore - strategyToken.balanceOf(address(cdoEpoch));
    assertApproxEqAbs(expectedBefore - cdoEpoch.expectedEpochInterest(), burned / 10, 1, 'opening reserve did not reset');
  }

  /// @notice No fees makes the expected ending entitlement invariant exact up to underlying rounding.
  function testWriteOffMidEpochZeroFees() external {
    testWriteOffMidEpochSettlementFuzz(180, 100_000 * ONE_SCALE, 9_000, 0, 0, false);
  }

  /// @notice A zero-APR epoch blocks mid-epoch deposits while still letting write-offs retain management-fee backing.
  function testWriteOffMidEpochZeroApr() external {
    initialProvidedApr = 0;
    _startWriteOffFeeEpoch(false, false);
    vm.prank(manager);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    vm.warp(block.timestamp + 180 days);

    address entrant = makeAddr('zero-apr-entrant');
    deal(defaultUnderlying, entrant, 1_000 * ONE_SCALE, true);
    vm.startPrank(entrant);
    underlying.approve(address(cdoEpoch), 1_000 * ONE_SCALE);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.depositDuringEpoch(1_000 * ONE_SCALE, address(AAtranche));
    vm.stopPrank();

    uint256 shares = AAtranche.balanceOf(borrower) * 9_000 / 10_000;
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(shares, address(AAtranche));
    assertGt(cdoEpoch.unclaimedFees(), 0, 'management fees were not preserved');
    assertEq(strategyToken.balanceOf(address(cdoEpoch)), cdoEpoch.lastNAVAA() + cdoEpoch.unclaimedFees(), 'fee backing lost');
    _settleWriteOffLender();
  }

  /// @notice Mid-epoch deposits remain blocked for economically active AA/BB books with AYS enabled.
  function testWriteOffMidEpochAYSGuard() external {
    _startWriteOffFeeEpoch(false, true);
    vm.prank(manager);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    vm.warp(block.timestamp + 180 days);
    vm.expectRevert(NotAllowed.selector);
    cdoEpoch.depositDuringEpoch(ONE_SCALE, address(AAtranche));
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(1_000 * ONE_TRANCHE, address(AAtranche));
    _settleWriteOffLender();
  }

  /// @notice A fixed-split dual-tranche vault rejects mid-epoch deposits and still settles write-offs across both tranches.
  /// @param burnBB Whether the borrower retires junior shares.
  function testWriteOffMidEpochFixedSplitBothTranches(bool burnBB) external {
    _startWriteOffFeeEpoch(false, true);
    _setFeeParams(TL_MULTISIG, 0, FULL_ALLOC, 0);
    vm.prank(owner);
    cdoEpoch.setIsAYSActive(false);
    vm.prank(manager);
    cdoEpoch.setIsDepositDuringEpochDisabled(false);
    vm.warp(block.timestamp + 182.5 days);
    vm.expectRevert(abi.encodeWithSelector(NotAllowed.selector));
    cdoEpoch.depositDuringEpoch(ONE_SCALE, address(AAtranche));
    uint256 ratio = cdoEpoch.trancheAPRSplitRatio();
    // Original 20,000 earns 2,000.
    assertEq(cdoEpoch.expectedEpochInterest(), 2_000 * ONE_SCALE, 'incorrect opening interest');
    if (burnBB) {
      vm.prank(makeAddr('write-off-fee-lender'));
      BBtranche.transfer(borrower, 5_000 * ONE_TRANCHE);
    }
    uint256 backing = strategyToken.balanceOf(address(cdoEpoch));
    vm.prank(borrower);
    cdoEpoch.writeOffDeposit(5_000 * ONE_TRANCHE, burnBB ? address(BBtranche) : address(AAtranche));
    uint256 retired = backing - strategyToken.balanceOf(address(cdoEpoch));
    uint256 interest = cdoEpoch.expectedEpochInterest();
    // Gross interest accrues at 10% of the surviving principal, independent of the yield split.
    assertApproxEqAbs(interest, 2_000 * ONE_SCALE - retired / 10, 1, 'gross interest proration wrong');
    uint256 aaNav = cdoEpoch.lastNAVAA();
    uint256 bbNav = cdoEpoch.lastNAVBB();
    _settleWriteOffLender();
    uint256 juniorYield = interest * (FULL_ALLOC - ratio) / FULL_ALLOC;
    assertEq(cdoEpoch.lastNAVAA(), aaNav + interest - juniorYield, 'AA settlement wrong');
    assertEq(cdoEpoch.lastNAVBB(), bbNav + juniorYield, 'BB settlement wrong');
    assertEq(cdoEpoch.lastNAVAA() + cdoEpoch.lastNAVBB(), backing - retired + interest, 'settlement does not conserve value');
  }

  /// @notice Upgrading both Fasanara proxies enforces the cash cap with an actual lender's APR-zero withdrawal.
  function testFasanaraForkCashInterestCapAfterUpgrade() external {
    // The live CDO has just settled epoch 103. The manager holds AA and can request in this buffer.
    vm.createSelectFork("mainnet", 26_479_487);
    IdleCDOEpochVariant vault = IdleCDOEpochVariant(0xf6223C567F21E33e859ED7A045773526E9E3c2D5);
    IdleCreditVault credit = IdleCreditVault(vault.strategy());
    assertFalse(vault.isEpochRunning());
    assertFalse(vault.isInterestMinted());
    assertEq(credit.unscaledApr(), 0);
    assertEq(credit.maxApr(), 0);
    {
      bytes32 adminSlot = bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1);
      ProxyAdmin admin = ProxyAdmin(address(uint160(uint256(vm.load(address(vault), adminSlot)))));
      IdleCDOEpochVariant implementation = new IdleCDOEpochVariant();
      assertLe(address(implementation).code.length, 24_576, 'CDO exceeds EIP-170');
      vm.prank(admin.owner());
      admin.upgrade(ITransparentUpgradeableProxy(address(vault)), address(implementation));
      ProxyAdmin strategyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(address(credit), adminSlot)))));
      IdleCreditVault strategyImplementation = new IdleCreditVault();
      vm.prank(strategyAdmin.owner());
      strategyAdmin.upgrade(ITransparentUpgradeableProxy(address(credit)), address(strategyImplementation));
    }
    vm.prank(credit.owner());
    credit.setMaxApr(12e18);

    address operator = credit.manager();
    address aa = vault.AATranche();
    vm.prank(operator);
    uint256 receipt = vault.requestWithdraw(1e18, aa);
    assertGt(receipt, 0);
    assertEq(credit.apr0TotalPrincipal(), receipt);
    skip(vault.bufferPeriod());
    vm.prank(operator);
    vault.startEpoch();
    vm.warp(vault.epochEndDate());

    uint256 principal = vault.getContractValue() + receipt;
    uint256 interest = principal * 12 * vault.epochDuration() / (365 days * 100) + vault.pendingWithdrawFees();
    uint256 cashDue = interest + credit.pendingWithdraws();
    address payer = credit.borrower();
    IERC20Detailed usdc = IERC20Detailed(USDC);
    uint256 balanceBefore = usdc.balanceOf(payer);
    assertGe(balanceBefore, cashDue + 1);
    vm.prank(payer);
    usdc.approve(address(vault), cashDue + 1);

    vm.startPrank(operator);
    vm.expectRevert(NotAllowed.selector);
    vault.stopEpoch(0, interest + 1);
    vault.stopEpoch(0, interest);
    vm.stopPrank();
    assertFalse(vault.defaulted());
    assertFalse(vault.isEpochRunning());
    assertEq(credit.epochNumber(), 105);
    assertEq(balanceBefore - usdc.balanceOf(payer), cashDue);
  }

  /// @notice Fund a pinned-fork settlement and return exact AA NAV per 1e18 shares.
  function _settleWriteOffFork(IdleCDOEpochVariant vault) internal returns (uint256) {
    IdleCreditVault credit = IdleCreditVault(vault.strategy());
    deal(USDC, credit.borrower(), 1_000_000_000 * ONE_SCALE, true);
    vm.prank(credit.borrower());
    IERC20Detailed(USDC).approve(address(vault), type(uint256).max);
    vm.warp(vault.epochEndDate());
    vm.prank(credit.manager());
    vault.stopEpoch(8e18, 0);
    assertFalse(vault.defaulted(), 'fork settlement defaulted');
    return vault.lastNAVAA() * ONE_TRANCHE / IERC20Detailed(vault.AATranche()).totalSupply();
  }

  /// @notice A settled-epoch ProxyAdmin upgrade preserves application slots and protects the next epoch's lenders.
  /// @dev Uses historical FalconX positions and a funded stop, then a real deposit by an admitted lender.
  function testWriteOffFalconXForkUpgrade() external {
    address proxy = 0x433D5B175148dA32Ffe1e1A37a939E1b7e79be4d;
    vm.createSelectFork('mainnet', 26272200);
    IdleCDOEpochVariant vault = IdleCDOEpochVariant(proxy);
    IdleCreditVault credit = IdleCreditVault(vault.strategy());
    // A running legacy epoch has no opening-fee snapshot. Finish it before the plain upgrade.
    _settleWriteOffFork(vault);
    bytes32[] memory beforeSlots = new bytes32[](310);
    for (uint256 i; i < beforeSlots.length; i++) beforeSlots[i] = vm.load(proxy, bytes32(i));
    bytes32 adminSlot = bytes32(uint256(keccak256('eip1967.proxy.admin')) - 1);
    ProxyAdmin admin = ProxyAdmin(address(uint160(uint256(vm.load(proxy, adminSlot)))));
    IdleCDOEpochVariant implementation = new IdleCDOEpochVariant();
    assertLe(address(implementation).code.length, 24_576, 'CDO exceeds EIP-170');
    vm.prank(admin.owner());
    admin.upgrade(ITransparentUpgradeableProxy(proxy), address(implementation));
    ProxyAdmin strategyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(address(credit), adminSlot)))));
    IdleCreditVault strategyImplementation = new IdleCreditVault();
    vm.prank(strategyAdmin.owner());
    strategyAdmin.upgrade(ITransparentUpgradeableProxy(address(credit)), address(strategyImplementation));
    for (uint256 i; i < beforeSlots.length; i++) assertEq(vm.load(proxy, bytes32(i)), beforeSlots[i], 'application slot changed');
    vm.warp(vault.epochEndDate() + vault.bufferPeriod());
    vm.prank(credit.manager());
    vault.startEpoch();
    assertEq(uint256(vm.load(proxy, bytes32(uint256(244)))), vault.unclaimedFees(), 'opening fees not initialized');
    vm.warp(vault.epochEndDate() - vault.epochDuration() / 2);
    address entrant = 0x01F211E10DE421c932C6ef70a72E2F210bac29CE;
    address tranche = vault.AATranche();
    deal(USDC, entrant, 5_000_000 * ONE_SCALE, true);
    vm.startPrank(entrant);
    IERC20Detailed(USDC).approve(proxy, type(uint256).max);
    vault.depositDuringEpoch(5_000_000 * ONE_SCALE, tranche);
    vm.stopPrank();
    vm.warp(block.timestamp + 1 days);
    vm.prank(credit.borrower());
    vault.writeOffDeposit(0, tranche);
    uint256 snap = vm.snapshot();
    uint256 baseline = _settleWriteOffFork(vault);
    vm.revertTo(snap);
    uint256 shares = IERC20Detailed(tranche).balanceOf(credit.borrower());
    vm.prank(credit.borrower());
    vault.writeOffDeposit(shares, tranche);
    assertGe(_settleWriteOffFork(vault), baseline, 'write-off reduced remaining holder price');
  }
}

/// @notice Six-decimal test asset for production-scale rounding in fee allocation.
contract FeeAllocationAsset is ERC20 {
  /// @notice Name the deterministic test asset.
  constructor() ERC20("Fee allocation USD", "faUSD") {}

  /// @notice Use USDC precision for dust and fee rounding scenarios.
  function decimals() public pure override returns (uint8) {
    return 6;
  }
}

/// @notice Exercise real CDO and strategy proxies locally, without unrelated fork dependencies.
contract CreditVaultManagementFeeAllocationTest is Test {
  using stdStorage for StdStorage;

  uint256 internal constant UNIT = 1e6;
  address internal owner = address(0xA0);
  address internal manager = address(0xA1);
  address internal borrower = address(0xA2);
  address internal alice = address(0xB1);
  address internal bob = address(0xB2);
  address internal carol = address(0xB3);
  FeeAllocationAsset internal asset;
  IdleCreditVault internal strategy;
  IdleCDOEpochVariant internal cdo;
  ProxyAdmin internal proxyAdmin;

  /// @notice Initialize an adaptive 90/10 TVL vault with a 1% annual management fee.
  function setUp() public {
    _deploy(true, 100000, 900 * UNIT, 100 * UNIT);
  }

  /// @notice Deploy real proxies and seed the requested capital distribution.
  /// @param adaptive Whether the vault recalculates its yield split on deposits.
  /// @param split Fixed yield split when adaptive allocation is disabled.
  /// @param aaAmount Initial AA principal.
  /// @param bbAmount Initial BB principal, or zero for an AA-only vault.
  function _deploy(bool adaptive, uint256 split, uint256 aaAmount, uint256 bbAmount) internal {
    vm.warp(1700000000);
    asset = new FeeAllocationAsset();
    proxyAdmin = new ProxyAdmin();
    strategy = IdleCreditVault(address(new TransparentUpgradeableProxy(address(new IdleCreditVault()), address(proxyAdmin), "")));
    strategy.initialize(address(asset), owner, manager, borrower, "Fee allocation", 10e18);
    // Existing allocation scenarios model a vault after its first successful settlement.
    stdstore.target(address(strategy)).sig(strategy.epochNumber.selector).checked_write(1);
    cdo = IdleCDOEpochVariant(address(new TransparentUpgradeableProxy(address(new IdleCDOEpochVariant()), address(proxyAdmin), "")));
    cdo.initialize(0, address(asset), owner, owner, address(0), address(strategy), split);
    vm.startPrank(owner);
    strategy.setWhitelistedCDO(address(cdo));
    cdo.setFeeParams(owner, 0, 0, 1000);
    cdo.setBBDepositEnabled(bbAmount != 0);
    cdo.setIsAYSActive(adaptive);
    vm.stopPrank();
    vm.startPrank(manager);
    cdo.setEpochParams(365 days, 0);
    strategy.setAprs(10e18, 10e18);
    cdo.setIsDepositDuringEpochDisabled(false);
    vm.stopPrank();
    _deposit(alice, true, aaAmount);
    if (bbAmount != 0) _deposit(carol, false, bbAmount);
  }

  /// @notice Fund and execute an ordinary tranche deposit.
  function _deposit(address account, bool senior, uint256 amount) internal {
    deal(address(asset), account, amount, true);
    vm.startPrank(account);
    asset.approve(address(cdo), amount);
    if (senior) cdo.depositAA(amount);
    else cdo.depositBB(amount);
    vm.stopPrank();
  }

  /// @notice Cash settlement funds the fixed receipt and the manager's chosen active interest.
  function testFixedAprOverridePaysCash() public {
    _checkFixedAprOverride(false);
  }

  /// @notice Minted settlement funds the same fixed receipt in cash and books active interest in strategy tokens.
  function testFixedAprOverrideMintsInterest() public {
    _checkFixedAprOverride(true);
  }

  /// @notice Switching to cash after a minted stop leaves the funded receipt available to claim.
  function testMintedToCashAfterEpochStart() public {
    _checkInterestModeSwitch(true);
  }

  /// @notice Switching to minted interest after a cash stop rolls the prior cash payment to the borrower.
  function testCashToMintedAfterEpochStart() public {
    _checkInterestModeSwitch(false);
  }

  /// @notice A zero-interest stop leaves no interest to roll over, so either mode is available in the buffer.
  function testInterestModeSwitchAfterZeroInterestStop() public {
    vm.prank(manager);
    strategy.setAprs(0, 0);
    _start();
    _stop(0);
    assertFalse(cdo.isEpochRunning());
    assertFalse(cdo.defaulted());
    assertEq(cdo.lastEpochInterest(), 0);

    vm.startPrank(owner);
    cdo.setIsInterestMinted(true);
    assertTrue(cdo.isInterestMinted());
    cdo.setIsInterestMinted(false);
    assertFalse(cdo.isInterestMinted());
    vm.stopPrank();
  }

  /// @notice Check borrower cash, a funded receipt and a new buffer deposit across two settlements.
  /// @param firstMinted Whether the first epoch's interest is minted.
  function _checkInterestModeSwitch(bool firstMinted) internal {
    _deploy(false, 100000, 900 * UNIT, 0);
    vm.startPrank(owner);
    cdo.setFeeParams(owner, 0, 0, 0);
    cdo.setIsInterestMinted(firstMinted);
    vm.stopPrank();
    _deposit(bob, true, 100 * UNIT);
    address aa = cdo.AATranche();
    vm.prank(bob);
    uint256 receipt = cdo.requestWithdraw(0, aa);
    assertEq(receipt, 110 * UNIT);
    _start();
    _stop(0);

    uint256 firstCash = firstMinted ? 0 : 90 * UNIT;
    assertEq(cdo.lastEpochInterest(), 90 * UNIT);
    assertEq(asset.balanceOf(address(strategy)), receipt + firstCash);
    vm.startPrank(owner);
    cdo.setIsInterestMinted(firstMinted);
    vm.expectRevert(NotAllowed.selector);
    cdo.setIsInterestMinted(!firstMinted);
    vm.stopPrank();
    _deposit(carol, true, 40 * UNIT);

    uint256 beforeStart = asset.balanceOf(borrower);
    _start();
    assertEq(asset.balanceOf(borrower) - beforeStart, firstCash + 40 * UNIT);
    assertEq(asset.balanceOf(address(strategy)), receipt);
    vm.prank(owner);
    cdo.setIsInterestMinted(!firstMinted);
    vm.prank(bob);
    cdo.claimWithdrawRequest();
    assertEq(asset.balanceOf(bob), receipt);

    // The second stop uses the new mode, and its payment rolls over on the following start.
    uint256 nextInterest = cdo.expectedEpochInterest();
    assertGt(nextInterest, 0);
    uint256 nextCash = firstMinted ? nextInterest : 0;
    uint256 beforeStop = asset.balanceOf(borrower);
    vm.warp(cdo.epochEndDate());
    vm.prank(manager);
    cdo.stopEpoch(10e18, 0);
    assertFalse(cdo.defaulted());
    assertEq(cdo.lastEpochInterest(), nextInterest);
    assertEq(beforeStop - asset.balanceOf(borrower), nextCash);
    _start();
    assertEq(asset.balanceOf(borrower), beforeStop);
    assertEq(asset.balanceOf(address(strategy)), 0);
  }

  /// @notice Check settlement and the next withdrawal quote in a one-year, fee-free 10% vault.
  /// @param minted Whether active interest is minted in strategy tokens.
  function _checkFixedAprOverride(bool minted) internal {
    _deploy(false, 100000, 900 * UNIT, 0);
    vm.startPrank(owner);
    cdo.setFeeParams(owner, 0, 0, 0);
    cdo.setIsInterestMinted(minted);
    vm.stopPrank();
    vm.prank(manager);
    cdo.setInstantWithdrawParams(1 days, 2e18, false);
    _deposit(bob, true, 100 * UNIT);
    address aa = cdo.AATranche();
    vm.prank(bob);
    assertEq(cdo.requestWithdraw(0, aa), 110 * UNIT);

    _start();
    vm.warp(cdo.epochEndDate());
    vm.prank(borrower);
    asset.approve(address(cdo), type(uint256).max);
    uint256 cashBefore = asset.balanceOf(borrower);
    vm.prank(manager);
    vm.expectRevert(NotAllowed.selector);
    cdo.stopEpochWithDuration(10e18, 70 * UNIT, 365 days, 0);
    vm.prank(manager);
    cdo.stopEpochWithDuration(10e18, 120 * UNIT, 365 days, 0);

    assertEq(cashBefore - asset.balanceOf(borrower), (minted ? 110 : 230) * UNIT);
    assertEq(cdo.lastEpochInterest(), 120 * UNIT);
    assertEq(cdo.lastNAVAA(), 1020 * UNIT);
    assertEq(strategy.unscaledApr(), 10e18);
    vm.prank(bob);
    cdo.claimWithdrawRequest();
    assertEq(asset.balanceOf(bob), 110 * UNIT);

    vm.prank(alice);
    uint256 receipt = cdo.requestWithdraw(100e18, aa);
    assertGt(receipt, 0);
    assertEq(strategy.pendingWithdraws(), receipt);
    assertEq(strategy.pendingInstantWithdraws(), 0);
    assertEq(strategy.apr0TotalPrincipal(), 0);

    // A separate, deliberate cut in the buffer still grants an instant exit.
    vm.prank(manager);
    strategy.setAprsWithBuffer(5e18, 365 days, 0);
    vm.prank(alice);
    uint256 instantReceipt = cdo.requestWithdraw(100e18, aa);
    assertGt(instantReceipt, 0);
    assertEq(strategy.pendingInstantWithdraws(), instantReceipt);
    assertEq(strategy.pendingWithdraws(), receipt);
  }

  /// @notice Start a fully configured fixed-rate epoch.
  function _start() internal {
    vm.prank(manager);
    cdo.startEpoch();
  }

  /// @notice Settle the epoch with full borrower funding and an optional interest override.
  function _stop(uint256 overrideInterest) internal {
    vm.warp(cdo.epochEndDate());
    deal(address(asset), borrower, 1000000 * UNIT, true);
    vm.prank(borrower);
    asset.approve(address(cdo), type(uint256).max);
    vm.prank(manager);
    cdo.stopEpoch(overrideInterest == 1 ? 0 : 10e18, overrideInterest);
  }

  /// @notice Cash and minted-interest launches waive pre-launch and first-epoch fees without a later catch-up.
  function testFuzz_firstEpochManagementFeeWaiver(bool minted) public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    stdstore.target(address(strategy)).sig(strategy.epochNumber.selector).checked_write(uint256(0));
    vm.startPrank(owner);
    cdo.setIsInterestMinted(minted);
    vm.warp(block.timestamp + 365 days);
    cdo.updateAccounting();
    cdo.setFeeParams(owner, 0, 0, 2000);
    vm.stopPrank();
    assertEq(cdo.unclaimedFees(), 0);
    assertEq(cdo.pendingManagementFees(), 0);
    assertEq(cdo.lastNAVAA(), 1000 * UNIT);
    assertEq(cdo.latestHarvestBlock(), block.timestamp);

    vm.warp(block.timestamp + 30 days);
    _deposit(bob, true, 100 * UNIT);
    assertEq(cdo.priceAA(), UNIT);
    assertEq(cdo.unclaimedFees(), 0);
    _start();
    vm.warp(block.timestamp + 100 days);
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.unclaimedFees(), 0);
    _stop(0);
    assertEq(strategy.epochNumber(), 1);
    assertEq(cdo.lastNAVAA(), 1210 * UNIT);
    assertEq(cdo.lastEpochInterest(), 110 * UNIT);
    assertEq(cdo.latestHarvestBlock(), block.timestamp);
    assertEq(cdo.managementFee(), 2000);

    vm.warp(block.timestamp + 30 days);
    vm.prank(owner);
    cdo.updateAccounting();
    uint256 accrued = 1210 * UNIT * 2000 * 30 days / 3153600000000;
    assertEq(cdo.unclaimedFees(), accrued);
    assertEq(cdo.lastNAVAA(), 1210 * UNIT - accrued);
  }

  /// @notice Both adaptive tranches waive launch fees, then pay fees by NAV after the first stop.
  /// @param minted Whether epoch interest is minted instead of paid in cash.
  function testFuzz_firstEpochWaiverWithBothTranches(bool minted) public {
    stdstore.target(address(strategy)).sig(strategy.epochNumber.selector).checked_write(uint256(0));
    vm.startPrank(owner);
    cdo.setIsInterestMinted(minted);
    vm.warp(block.timestamp + 365 days);
    cdo.updateAccounting();
    vm.stopPrank();
    assertEq(cdo.unclaimedFees(), 0);
    assertEq(cdo.lastNAVAA(), 900 * UNIT);
    assertEq(cdo.lastNAVBB(), 100 * UNIT);
    assertEq(cdo.trancheAPRSplitRatio(), 81000);

    _start();
    vm.warp(block.timestamp + 100 days);
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.unclaimedFees(), 0);
    _stop(0);
    assertEq(strategy.epochNumber(), 1);
    assertEq(cdo.unclaimedFees(), 0);
    assertEq(cdo.pendingManagementFees(), 0);
    assertEq(cdo.lastNAVAA(), 981 * UNIT);
    assertEq(cdo.lastNAVBB(), 119 * UNIT);
    assertEq(cdo.latestHarvestBlock(), block.timestamp);

    // Only the post-stop interval is charged, using NAV rather than the adaptive yield split.
    vm.warp(block.timestamp + 30 days);
    vm.prank(owner);
    cdo.updateAccounting();
    uint256 accrued = 1100 * UNIT * 1000 * 30 days / 3153600000000;
    uint256 juniorFee = accrued * 119 / 1100;
    assertEq(cdo.unclaimedFees(), accrued);
    assertEq(cdo.lastNAVAA(), 981 * UNIT - accrued + juniorFee);
    assertEq(cdo.lastNAVBB(), 119 * UNIT - juniorFee);
  }

  /// @notice First-epoch mid-entry minting and the implied price omit management expenses consistently.
  function test_firstEpochMidDepositAndImpliedPrice() public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    stdstore.target(address(strategy)).sig(strategy.epochNumber.selector).checked_write(uint256(0));
    IdleCreditVaultImpliedPrice helper = new IdleCreditVaultImpliedPrice();
    _start();
    vm.warp(block.timestamp + 365 days / 2);
    assertEq(helper.impliedVirtualPrice(cdo.AATranche()), 1050000);
    deal(address(asset), bob, 100 * UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), 100 * UNIT);
    uint256 shares = cdo.depositDuringEpoch(100 * UNIT, cdo.AATranche());
    vm.stopPrank();
    assertEq(shares, uint256(105 * UNIT) * 1000e18 / (1100 * UNIT));
    assertEq(cdo.unclaimedFees(), 0);
    vm.warp(cdo.epochEndDate());
    uint256 projected = helper.impliedVirtualPrice(cdo.AATranche());
    _stop(0);
    assertEq(cdo.priceAA(), projected);
    assertEq(cdo.lastEpochInterest(), 105 * UNIT);
    assertEq(cdo.unclaimedFees(), 0);
  }

  /// @notice First-epoch receipts waive management fees while retaining performance fees and exact previews.
  function test_firstEpochWithdrawalFeeWaiver() public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    stdstore.target(address(strategy)).sig(strategy.epochNumber.selector).checked_write(uint256(0));
    address tranche = cdo.AATranche();
    vm.prank(owner);
    cdo.setFeeParams(owner, 10000, 0, 1000);
    vm.prank(alice);
    ERC20(tranche).transfer(bob, 500e18);
    vm.warp(block.timestamp + 30 days);
    assertEq(cdo.maxWithdrawable(bob, tranche), 545 * UNIT);
    vm.prank(bob);
    uint256 receipt = cdo.requestWithdraw(0, tranche);
    assertEq(receipt, 545 * UNIT);
    assertEq(cdo.pendingWithdrawFees(), 5 * UNIT);
    assertEq(cdo.unclaimedFees(), 0);
    _start();
    _stop(0);
    assertEq(asset.balanceOf(owner), 10 * UNIT);
    vm.prank(bob);
    cdo.claimWithdrawRequest();
    assertEq(asset.balanceOf(bob), receipt);
  }

  /// @notice A delayed zero-interest stop activates fees at execution, not the scheduled epoch end.
  function test_firstZeroInterestStopActivatesManagementFees() public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    stdstore.target(address(strategy)).sig(strategy.epochNumber.selector).checked_write(uint256(0));
    vm.prank(manager);
    strategy.setAprs(0, 0);
    _start();
    vm.warp(cdo.epochEndDate() + 30 days);
    vm.prank(manager);
    cdo.stopEpoch(0, 0);
    assertEq(strategy.epochNumber(), 1);
    assertEq(cdo.latestHarvestBlock(), block.timestamp);
    assertEq(cdo.lastEpochInterest(), 0);
    assertEq(cdo.lastNAVAA(), 1000 * UNIT);
    vm.warp(block.timestamp + 365 days);
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.unclaimedFees(), 10 * UNIT);
  }

  /// @notice A successful first stop with an explicit loss still activates fees only on the remaining NAV.
  function test_firstLossStopActivatesManagementFees() public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    stdstore.target(address(strategy)).sig(strategy.epochNumber.selector).checked_write(uint256(0));
    vm.prank(manager);
    strategy.setAprs(0, 0);
    _start();
    vm.warp(cdo.epochEndDate());
    vm.prank(manager);
    cdo.stopEpochWithDuration(0, 0, 365 days, 100 * UNIT);
    assertFalse(cdo.defaulted());
    assertEq(strategy.epochNumber(), 1);
    assertEq(cdo.unclaimedFees(), 0);
    assertEq(cdo.lastNAVAA(), 900 * UNIT);
    vm.warp(block.timestamp + 365 days);
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.unclaimedFees(), 9 * UNIT);
  }

  /// @notice A reverted stop or first-epoch borrower default cannot activate management fees.
  function test_firstFailedStopDoesNotActivateManagementFees() public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    stdstore.target(address(strategy)).sig(strategy.epochNumber.selector).checked_write(uint256(0));
    _start();
    vm.prank(manager);
    vm.expectRevert(bytes4(keccak256("NotAllowed()")));
    cdo.stopEpoch(10e18, 0);
    assertEq(strategy.epochNumber(), 0);
    vm.warp(cdo.epochEndDate());
    // The borrower has not approved repayment, so this stop takes the hard-default path.
    vm.prank(manager);
    cdo.stopEpoch(10e18, 0);
    assertTrue(cdo.defaulted());
    assertEq(strategy.epochNumber(), 0);
    assertEq(cdo.unclaimedFees(), 0);
  }

  /// @notice An upgrade-time first-epoch exemption preserves fees already booked by the old implementation.
  function test_firstEpochWaiverPreservesBookedFees() public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    vm.warp(block.timestamp + 365 days);
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.unclaimedFees(), 10 * UNIT);
    // Model a legacy first-epoch vault that accrued fees before receiving this policy.
    stdstore.target(address(strategy)).sig(strategy.epochNumber.selector).checked_write(uint256(0));
    proxyAdmin.upgrade(ITransparentUpgradeableProxy(address(cdo)), address(new IdleCDOEpochVariant()));
    vm.warp(block.timestamp + 365 days);
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.unclaimedFees(), 10 * UNIT);
    assertEq(cdo.lastNAVAA(), 990 * UNIT);
    _start();
    _stop(0);
    assertEq(asset.balanceOf(owner), 10 * UNIT);
    assertEq(cdo.lastNAVAA(), 1089 * UNIT);
  }

  /// @notice Fees follow 90/10 NAV even though the adaptive yield split is 81/19.
  function test_managementFeeUsesNAVInsteadOfYieldOrLossSplit() public {
    assertEq(cdo.trancheAPRSplitRatio(), 81000);
    vm.warp(block.timestamp + 365 days);
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.lastNAVAA(), 891 * UNIT);
    assertEq(cdo.lastNAVBB(), 99 * UNIT);
    assertEq(cdo.unclaimedFees(), 10 * UNIT);
    assertFalse(cdo.paused());
    assertFalse(cdo.defaulted());
  }

  /// @notice Buffer deposits charge the existing positions their proportional elapsed expenses.
  function test_bufferDepositWithAYSChargesBothTranches() public {
    _start();
    _stop(0);
    vm.prank(manager);
    cdo.setEpochParams(365 days, 5 days);
    uint256 aaBefore = cdo.lastNAVAA();
    uint256 bbBefore = cdo.lastNAVBB();
    uint256 totalBefore = aaBefore + bbBefore;
    uint256 accrued = totalBefore * 1000 * 2 days / 3153600000000;
    uint256 bbFee = accrued * bbBefore / totalBefore;
    vm.warp(block.timestamp + 2 days);
    _deposit(bob, true, 100 * UNIT);
    assertEq(cdo.lastNAVAA(), aaBefore - (accrued - bbFee) + 100 * UNIT);
    assertEq(cdo.lastNAVBB(), bbBefore - bbFee);
    assertEq(cdo.unclaimedFees(), accrued);
  }

  /// @notice Fees accrued by a setter remain correctly classified by views and the next accounting call.
  function test_feeRateChangesDoNotLosePendingFeeClassification() public {
    vm.warp(block.timestamp + 365 days);
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, 2000);
    assertEq(cdo.virtualPrice(cdo.AATranche()), 990000);
    assertEq(cdo.virtualPrice(cdo.BBTranche()), 990000);
    vm.warp(block.timestamp + 365 days);
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.lastNAVAA(), 873180000);
    assertEq(cdo.lastNAVBB(), 97020000);
    assertEq(cdo.unclaimedFees(), 29800000);
  }

  /// @notice Withdrawal requests checkpoint the same proportional fee before removing principal.
  function test_bufferWithdrawalChargesBothTranches() public {
    vm.warp(block.timestamp + 36.5 days);
    address junior = cdo.BBTranche();
    uint256 shares = ERC20(junior).balanceOf(carol) / 2;
    vm.prank(carol);
    cdo.requestWithdraw(shares, junior);
    assertEq(cdo.lastNAVAA(), 899100000);
    assertApproxEqAbs(cdo.lastNAVBB(), 49950000, 1);
  }

  /// @notice Settlement splits gross yield independently from proportional management expenses.
  function test_stopAllocatesManagementFeeByNAV() public {
    _start();
    _stop(0);
    assertEq(cdo.lastNAVAA(), 972 * UNIT);
    assertEq(cdo.lastNAVBB(), 118 * UNIT);
    assertEq(cdo.unclaimedFees(), 0);
  }

  /// @notice Performance fees remain assessed on aggregate gains net of management expenses.
  function test_stopPreservesPerformanceFeeBase() public {
    vm.prank(owner);
    cdo.setFeeParams(owner, 10000, 0, 1000);
    _start();
    _stop(0);
    assertEq(cdo.lastNAVAA(), 964710000);
    assertEq(cdo.lastNAVBB(), 116290000);
    assertEq(asset.balanceOf(owner), 19 * UNIT);
  }

  /// @notice Normal mid-epoch actions change backing only by principal, even while interest accrues.
  function testFuzz_unsettledInterestDoesNotEnterBacking(uint8 steps, uint256 seed, bool minted) public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    vm.startPrank(owner);
    cdo.setFeeParams(owner, 10000, 0, 1000);
    cdo.setIsInterestMinted(minted);
    vm.stopPrank();
    _start();
    steps = uint8(bound(steps, 1, 8));
    uint256 start = block.timestamp;
    uint256 backing = strategy.balanceOf(address(cdo));
    for (uint256 i; i < steps; i++) {
      vm.warp(start + (i + 1) * 365 days / (uint256(steps) + 1));
      uint256 choice = uint256(keccak256(abi.encode(seed, i)));
      uint256 feesBefore = cdo.unclaimedFees();
      uint256 accruedFee = (backing - feesBefore) * 1000 * (block.timestamp - cdo.latestHarvestBlock()) / (100000 * 365 days);
      backing = uint256(int256(backing) + _unsettledInterestAction(choice % 5, choice));
      assertEq(strategy.balanceOf(address(cdo)), backing, "only principal changes backing");
      assertEq(cdo.unclaimedFees(), feesBefore + (choice % 5 == 4 ? 0 : accruedFee), "only management fees booked");
      assertEq(backing + cdo.pendingManagementFees(), cdo.lastNAVAA() + cdo.lastNAVBB() + cdo.unclaimedFees(), "backing reconciles with saved NAV");
    }
    // Skim any last raw donation before checking settlement against the independent fee formula.
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(strategy.balanceOf(address(cdo)), backing);
    assertGt(cdo.expectedEpochInterest(), 0, "interest exists but is not minted yet");
    _assertEpochFeeSettlement(0, minted);
  }

  /// @notice Execute a normal action and return its independently calculated principal change.
  /// @param action Checkpoint, fee setter, deposit, write-off, or raw donation.
  /// @param seed Select amounts for the action.
  /// @return delta Signed principal minted or burned by this action.
  function _unsettledInterestAction(uint256 action, uint256 seed) internal returns (int256 delta) {
    if (action == 0) {
      vm.prank(owner);
      cdo.updateAccounting();
    } else if (action == 1) {
      vm.prank(owner);
      cdo.setFeeParams(owner, 10000, 0, 1000);
    } else if (action == 2) {
      uint256 amount = (seed % 1000 + 1) * UNIT;
      deal(address(asset), bob, amount, true);
      vm.startPrank(bob);
      asset.approve(address(cdo), amount);
      cdo.depositDuringEpoch(amount, cdo.AATranche());
      vm.stopPrank();
      delta = int256(amount);
    } else if (action == 3) {
      vm.prank(owner);
      cdo.updateAccounting();
      ERC20 tranche = ERC20(cdo.AATranche());
      uint256 shares = tranche.balanceOf(alice) / 2;
      delta = -int256(shares * cdo.lastNAVAA() / tranche.totalSupply());
      vm.prank(alice);
      tranche.transfer(borrower, shares);
      vm.prank(borrower);
      cdo.writeOffDeposit(shares, address(tranche));
    } else {
      uint256 priceBefore = cdo.virtualPrice(cdo.AATranche());
      uint256 amount = (seed % 1000 + 1) * UNIT;
      deal(address(asset), bob, amount * 2, true);
      vm.startPrank(bob);
      asset.transfer(address(cdo), amount);
      asset.transfer(address(strategy), amount);
      vm.stopPrank();
      assertEq(cdo.virtualPrice(cdo.AATranche()), priceBefore, "raw donations do not enter virtual price");
    }
  }

  /// @notice Receipt holders cannot donate strategy tokens or call the CDO-only minting entrypoints.
  function test_unsettledInterestCannotEnterThroughStrategyEntrypoints() public {
    address tranche = cdo.AATranche();
    vm.prank(alice);
    cdo.requestWithdraw(100e18, tranche);
    assertGt(strategy.balanceOf(alice), 0, "user owns real receipt tokens");
    vm.startPrank(alice);
    vm.expectRevert(NotAllowed.selector);
    strategy.transfer(address(cdo), 1);
    strategy.approve(bob, 1);
    vm.expectRevert(NotAllowed.selector);
    strategy.mintStrategyTokens(1);
    vm.expectRevert(NotAllowed.selector);
    strategy.deposit(1);
    vm.expectRevert(NotAllowed.selector);
    strategy.burnStrategyTokens(1);
    vm.stopPrank();
    vm.prank(bob);
    vm.expectRevert(NotAllowed.selector);
    strategy.transferFrom(alice, address(cdo), 1);
  }

  /// @notice Recovery is a deliberate exception: above-par backing can be minted while active fees are waived.
  function test_defaultRecoveryIncreasesBackingOutsideSuccessfulSettlement() public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    vm.prank(owner);
    cdo.setFeeParams(owner, 10000, 0, 1000);
    _start();
    uint256 epoch = strategy.epochNumber();
    uint256 backing = strategy.balanceOf(address(cdo));
    vm.warp(cdo.epochEndDate());
    // No borrower payment occurs, so the epoch defaults without minting its interest.
    vm.prank(manager);
    cdo.stopEpoch(0, 0);
    assertTrue(cdo.defaulted());
    assertEq(strategy.balanceOf(address(cdo)), backing);
    assertEq(cdo.unclaimedFees(), 10 * UNIT, "only management fees before recovery");
    deal(address(asset), bob, 1200 * UNIT, true);
    vm.prank(bob);
    asset.approve(address(strategy), 1200 * UNIT);
    vm.prank(manager);
    cdo.finalizeDefault(1200 * UNIT, bob);
    assertEq(strategy.epochNumber(), epoch, "no successful epoch settlement");
    assertGt(strategy.balanceOf(address(cdo)), backing, "recovery minted additional backing");
    assertApproxEqAbs(cdo.lastNAVAA(), 1200 * UNIT, 1);
    assertEq(cdo.fee(), 0, "recovery disables performance fees");
    assertEq(cdo.unclaimedFees(), 0, "recovery waives accrued fees");
  }

  /// @notice Allocating management expenses early must not increase the performance-fee base.
  function testFuzz_epochPerformanceFeeCheckpoints(uint8 checkpoints, bool pendingOnly, bool minted) public {
    checkpoints = uint8(bound(checkpoints, 0, 3));
    vm.startPrank(owner);
    cdo.setFeeParams(owner, 10000, 0, 1000);
    cdo.setIsInterestMinted(minted);
    vm.stopPrank();
    _start();
    uint256 start = block.timestamp;
    for (uint256 i; i < checkpoints; i++) {
      vm.warp(start + (i + 1) * 365 days / (uint256(checkpoints) + 1));
      vm.startPrank(owner);
      cdo.setFeeParams(owner, 10000, 0, 1000);
      if (!pendingOnly) cdo.updateAccounting();
      vm.stopPrank();
    }
    _assertEpochFeeSettlement(0, minted);
  }

  /// @notice Positive interest below, equal to, or above all epoch expenses uses a clamped fee base.
  function test_epochPerformanceFeeThresholdAfterCheckpoint() public {
    uint256[4] memory rates = [uint256(0), 0.7e18, 0.9975e18, 10e18];
    for (uint256 i; i < rates.length; i++) {
      _deploy(false, 100000, 1000 * UNIT, 0);
      vm.prank(owner);
      cdo.setFeeParams(owner, 10000, 0, 1000);
      vm.prank(manager);
      strategy.setAprs(rates[i], rates[i]);
      _start();
      vm.warp(block.timestamp + 182.5 days);
      vm.prank(owner);
      cdo.updateAccounting();
      _assertEpochFeeSettlement(0, false);
    }
  }

  /// @notice A new deposit pays only its marginal performance fee when prior expenses absorb existing yield.
  function test_epochPerformanceFeeMidDepositCrossesThreshold() public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    vm.prank(owner);
    cdo.setFeeParams(owner, 10000, 0, 2000);
    vm.prank(manager);
    strategy.setAprs(1e18, 1e18);
    _start();
    vm.warp(block.timestamp + 182.5 days);
    vm.prank(owner);
    cdo.setFeeParams(owner, 10000, 0, 0);
    deal(address(asset), bob, 1000 * UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), 1000 * UNIT);
    uint256 shares = cdo.depositDuringEpoch(1000 * UNIT, cdo.AATranche());
    vm.stopPrank();
    assertEq(shares, 1004.5e18);
    _assertEpochFeeSettlement(0, false);
    uint256 supply = ERC20(cdo.AATranche()).totalSupply();
    assertApproxEqAbs(shares * cdo.lastNAVAA() / supply, 1004500000, 1, "entrant net entitlement");
    assertApproxEqAbs((supply - shares) * cdo.lastNAVAA() / supply, 1000 * UNIT, 1, "incumbent net entitlement");
  }

  /// @notice Recalling principal with the close sentinel charges the same fees as normal settlement.
  function test_epochPerformanceFeeClosingMatchesNormalStop() public {
    vm.prank(owner);
    cdo.setFeeParams(owner, 10000, 0, 1000);
    _start();
    vm.warp(block.timestamp + 182.5 days);
    vm.prank(owner);
    cdo.updateAccounting();
    vm.warp(cdo.epochEndDate());
    uint256 snapshot = vm.snapshot();
    _assertEpochFeeSettlement(0, false);
    uint256 totalFees = asset.balanceOf(owner);
    uint256 aaNAV = cdo.lastNAVAA();
    uint256 bbNAV = cdo.lastNAVBB();
    vm.revertTo(snapshot);
    deal(address(asset), borrower, 1000000 * UNIT, true);
    vm.prank(borrower);
    asset.approve(address(cdo), type(uint256).max);
    vm.prank(manager);
    cdo.stopEpoch(0, 1);
    assertEq(asset.balanceOf(owner), totalFees);
    assertEq(cdo.lastNAVAA(), aaNAV);
    assertEq(cdo.lastNAVBB(), bbNAV);
    assertEq(cdo.unclaimedFees(), 0);
  }

  /// @notice Closing pays the final management fee and preserves the payout for a delayed withdrawal.
  function test_closeStopsManagementFeeAccrual() public {
    _deposit(bob, true, 100 * UNIT);
    _start();
    _stop(1);
    assertEq(asset.balanceOf(owner), 11 * UNIT, "final year fee on 1100 principal");
    assertEq(cdo.managementFee(), 0);

    address tranche = cdo.AATranche();
    uint256 shares = IERC20(tranche).balanceOf(bob);
    vm.startPrank(alice);
    cdo.requestWithdraw(shares, tranche);
    cdo.claimWithdrawRequest();
    vm.stopPrank();

    vm.warp(block.timestamp + 90 days);
    vm.startPrank(bob);
    cdo.requestWithdraw(shares, tranche);
    cdo.claimWithdrawRequest();
    vm.stopPrank();
    assertEq(asset.balanceOf(bob), asset.balanceOf(alice), "equal shares must receive equal payouts");
    assertEq(cdo.unclaimedFees(), 0, "fees accrued after close");
  }

  /// @notice Prior unpaid and buffer-booked fees are excluded by the opening snapshot exactly once.
  function test_epochPerformanceFeeCarriedFeesAndOpeningCheckpoint() public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    vm.prank(owner);
    cdo.setFeeParams(owner, 10000, 0, 1000);
    vm.prank(manager);
    strategy.setAprs(0, 0);
    _start();
    _assertEpochFeeSettlement(0, false);
    assertEq(cdo.unclaimedFees(), 10 * UNIT);
    vm.warp(block.timestamp + 182.5 days);
    vm.prank(owner);
    cdo.setFeeParams(owner, 10000, 0, 1000);
    assertEq(cdo.pendingManagementFees(), 4950000);
    uint256 openingFees = cdo.unclaimedFees();
    _start();
    assertEq(cdo.pendingManagementFees(), 0, "opening fees must already be allocated");
    assertEq(cdo.lastNAVAA(), 985050000);
    vm.warp(block.timestamp + 182.5 days);
    vm.prank(owner);
    cdo.updateAccounting();
    _assertEpochFeeSettlement(openingFees, false);
  }

  /// @notice Starting the epoch allocates buffer fees identically with or without a prior setter checkpoint.
  function test_epochPerformanceFeeOpeningCheckpointBookingOrder() public {
    for (uint256 mode; mode < 2; mode++) {
      _deploy(false, 100000, 1000 * UNIT, 0);
      vm.prank(owner);
      cdo.setFeeParams(owner, 10000, 0, 1000);
      vm.warp(block.timestamp + 182.5 days);
      if (mode != 0) {
        vm.prank(owner);
        cdo.setFeeParams(owner, 10000, 0, 1000);
      }
      _start();
      assertEq(cdo.openingUnclaimedFees(), 5 * UNIT);
      assertEq(cdo.pendingManagementFees(), 0);
      assertEq(cdo.lastNAVAA(), 995 * UNIT);
      _assertEpochFeeSettlement(5 * UNIT, false);
      assertEq(asset.balanceOf(owner), 23905000);
      assertEq(cdo.lastNAVAA(), 1075595000);
    }
  }

  /// @notice Fixed receipt fees neither inflate nor reduce the active pool's performance-fee base.
  function testFuzz_epochPerformanceFeeWithPendingReceipts(bool minted) public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    vm.startPrank(owner);
    cdo.setFeeParams(owner, 10000, 0, 1000);
    cdo.setIsInterestMinted(minted);
    vm.stopPrank();
    vm.startPrank(alice);
    cdo.requestWithdraw(100e18, cdo.AATranche());
    vm.stopPrank();
    assertEq(cdo.pendingWithdrawFees(), 1900000);
    uint256 receipt = strategy.withdrawsRequests(alice);
    _start();
    vm.warp(block.timestamp + 182.5 days);
    vm.prank(owner);
    cdo.updateAccounting();
    _assertEpochFeeSettlement(0, minted);
    assertEq(strategy.withdrawsRequests(alice), receipt, "fixed receipt changed");
    vm.prank(alice);
    cdo.claimWithdrawRequest();
    assertEq(asset.balanceOf(alice), receipt);
  }

  /// @notice Write-offs retain incurred expenses even after discounted entries or a complete LP exit.
  function testFuzz_epochPerformanceFeeAfterWriteOff(bool minted, bool exitAll, bool withDeposit) public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    vm.startPrank(owner);
    cdo.setFeeParams(owner, 10000, 0, 1000);
    cdo.setIsInterestMinted(minted);
    vm.stopPrank();
    _start();
    vm.warp(block.timestamp + 91.25 days);
    if (withDeposit) {
      deal(address(asset), bob, 500 * UNIT, true);
      vm.startPrank(bob);
      asset.approve(address(cdo), 500 * UNIT);
      cdo.depositDuringEpoch(500 * UNIT, cdo.AATranche());
      vm.stopPrank();
    }
    vm.warp(cdo.epochEndDate() - 182.5 days);
    ERC20 tranche = ERC20(cdo.AATranche());
    uint256 shares = tranche.balanceOf(alice);
    vm.prank(alice);
    tranche.transfer(borrower, exitAll ? shares : shares / 2);
    if (exitAll) {
      vm.startPrank(address(1));
      tranche.transfer(borrower, tranche.balanceOf(address(1)));
      vm.stopPrank();
      vm.startPrank(bob);
      tranche.transfer(borrower, tranche.balanceOf(bob));
      vm.stopPrank();
    }
    vm.startPrank(borrower);
    cdo.writeOffDeposit(tranche.balanceOf(borrower), address(tranche));
    vm.stopPrank();
    assertGt(cdo.unclaimedFees(), 0, "write-off waived incurred management fees");
    _assertEpochFeeSettlement(0, minted);
  }

  /// @notice A last-lender write-off leaves locked minimum shares, and carried fees stay separate next epoch.
  function test_epochPerformanceFeeAfterLastLenderWriteOff() public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    vm.prank(owner);
    cdo.setFeeParams(owner, 10000, 0, 1000);
    _start();
    vm.warp(block.timestamp + 182.5 days);
    ERC20 tranche = ERC20(cdo.AATranche());
    uint256 shares = tranche.balanceOf(alice);
    vm.prank(alice);
    tranche.transfer(borrower, shares);
    vm.prank(borrower);
    cdo.writeOffDeposit(shares, address(tranche));
    // The locked minimum-liquidity shares cannot be transferred by the exiting lender.
    assertGt(cdo.lastNAVAA(), 0, "locked shares retain NAV");
    _assertEpochFeeSettlement(0, false);
    uint256 openingFees = cdo.unclaimedFees();
    _start();
    _assertEpochFeeSettlement(openingFees, false);
  }

  /// @notice Compare independent fee totals, tranche NAV and projected prices against funded settlement.
  /// @param openingFees Fees carried into the epoch, already allocated to saved NAV.
  /// @param minted Whether the fee receiver is paid with AA shares instead of cash.
  function _assertEpochFeeSettlement(uint256 openingFees, bool minted) internal {
    vm.warp(cdo.epochEndDate());
    vm.startPrank(owner);
    cdo.setFeeParams(owner, cdo.fee(), 0, cdo.managementFee());
    vm.stopPrank();
    uint256 management = cdo.unclaimedFees() - openingFees;
    // Ordinary flows reconcile backing with saved NAV; only unallocated fees remain between them.
    assertEq(cdo.getContractValue() + cdo.pendingManagementFees(), cdo.lastNAVAA() + cdo.lastNAVBB(), "ordinary NAV reconciliation");
    uint256 interest = cdo.expectedEpochInterest() - cdo.pendingWithdrawFees();
    uint256 performance = interest > management ? (interest - management) * cdo.fee() / 100000 : 0;
    uint256 totalFees = openingFees + management + performance + cdo.pendingWithdrawFees();
    uint256 finalNAV = cdo.lastNAVAA() + cdo.lastNAVBB() == 0 ? 0 : cdo.getContractValue() + interest - performance;
    uint256 paidBefore = asset.balanceOf(owner);
    IdleCreditVaultImpliedPrice helper = new IdleCreditVaultImpliedPrice();
    uint256 aaPrice = helper.impliedVirtualPrice(cdo.AATranche());
    uint256 bbPrice = helper.impliedVirtualPrice(cdo.BBTranche());
    _stop(0);
    assertFalse(cdo.defaulted());
    assertEq(cdo.pendingManagementFees(), 0);
    assertApproxEqAbs(cdo.lastNAVAA() + cdo.lastNAVBB(), finalNAV + (minted ? totalFees : 0), 1, "settled NAV");
    if (minted) {
      uint256 feeValue = ERC20(cdo.AATranche()).balanceOf(owner) * cdo.lastNAVAA() / ERC20(cdo.AATranche()).totalSupply();
      assertApproxEqAbs(feeValue, totalFees, 1, "minted fees");
      assertEq(cdo.unclaimedFees(), 0);
    } else {
      assertEq(asset.balanceOf(owner) - paidBefore + cdo.unclaimedFees(), totalFees, "cash and carried fees");
    }
    // An empty tranche has no incumbent price to preserve if fee shares initialize it.
    if (aaPrice != 0) assertEq(cdo.priceAA(), aaPrice, "AA implied price");
    assertEq(cdo.priceBB(), bbPrice, "BB implied price");
  }

  /// @notice Fees greater than interest are still expenses shared by NAV and carried if unpaid.
  function test_lowInterestDoesNotChargeAllFeesToBB() public {
    _start();
    _stop(5 * UNIT);
    assertEq(cdo.lastNAVAA(), 895050000);
    assertEq(cdo.lastNAVBB(), 99950000);
    assertEq(cdo.unclaimedFees(), 5 * UNIT);
    assertFalse(cdo.defaulted());
  }

  /// @notice Equal total interest and fees still redistribute NAV because their allocation rules differ.
  function test_zeroNetGainStillAllocatesManagementFeesByNAV() public {
    _start();
    _stop(10 * UNIT);
    assertEq(cdo.lastNAVAA(), 899100000);
    assertEq(cdo.lastNAVBB(), 100900000);
    assertEq(cdo.unclaimedFees(), 0);
  }

  /// @notice A one-microdollar BB position survives fee checkpoints without defaulting while blocking mid-epoch entry.
  function test_tinyBBDoesNotBlockAccountingAndBlocksMidEpochDeposit() public {
    _deploy(false, 100000, 1000 * UNIT, 1);
    _start();
    vm.warp(block.timestamp + 1 days);
    address aa = cdo.AATranche();
    deal(address(asset), bob, 1000 * UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), 1000 * UNIT);
    vm.expectRevert(NotAllowed.selector);
    cdo.depositDuringEpoch(1000 * UNIT, aa);
    vm.stopPrank();
    vm.prank(owner);
    cdo.updateAccounting();
    assertGt(cdo.unclaimedFees(), 1);
    assertEq(cdo.lastNAVBB(), 1);
    assertFalse(cdo.defaulted());
    _stop(0);
    assertFalse(cdo.defaulted());
  }

  /// @notice Splitting fees by NAV leaves genuine investment losses junior-first.
  function test_creditLossRemainsBBFirstAfterManagementFee() public {
    vm.warp(block.timestamp + 365 days);
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, 1000);
    vm.prank(address(cdo));
    strategy.burnStrategyTokens(20 * UNIT);
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.lastNAVAA(), 891 * UNIT);
    assertEq(cdo.lastNAVBB(), 79 * UNIT);
  }

  /// @notice Credit losses that exhaust BB still reject ordinary deposits and support forced shutdown.
  function test_realCreditLossStillTriggersDefaultGuard() public {
    vm.warp(block.timestamp + 365 days);
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, 1000);
    vm.prank(address(cdo));
    strategy.burnStrategyTokens(99 * UNIT);
    deal(address(asset), bob, UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), UNIT);
    vm.expectRevert(IdleCDOCreditVault.Default.selector);
    cdo.depositAA(UNIT);
    vm.stopPrank();
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.lastNAVAA(), 891 * UNIT);
    assertEq(cdo.lastNAVBB(), 0);
    assertTrue(cdo.paused());
  }

  /// @notice Even the maximum fee leaves positive BB NAV one second before the 50-year boundary.
  function test_managementFeesLeaveBBDustBeforeFiftyYears() public {
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, 2000);
    vm.warp(block.timestamp + 50 * 365 days - 1);
    vm.prank(owner);
    cdo.updateAccounting();
    // The final underlying unit belongs to BB because its fee share rounds down.
    assertEq(cdo.unclaimedFees(), 1000 * UNIT - 1);
    assertEq(cdo.lastNAVBB(), 1);
    assertEq(cdo.getContractValue(), 1);
    assertFalse(cdo.paused());
  }

  /// @notice Fee-only checkpoints shrink the next accrual base without resetting saved tranche NAV.
  function test_feeCheckpointsDelayFeeOnlyWipe() public {
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, 2000);
    for (uint256 i; i < 2; i++) {
      vm.warp(block.timestamp + 25 * 365 days);
      vm.prank(owner);
      cdo.setFeeParams(owner, 0, 0, 2000);
    }
    // The two 25-year periods charge $500 and then $250, not $500 twice.
    assertEq(cdo.pendingManagementFees(), 750 * UNIT);
    assertEq(cdo.lastNAVAA() + cdo.lastNAVBB(), 1000 * UNIT);
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.lastNAVBB(), 25 * UNIT);
    assertFalse(cdo.paused());
  }

  /// @notice Rate changes and fee-only checkpoints cannot accelerate a BB wipe before 50 years.
  /// @param elapsed Total time since saved NAV was last reconciled.
  /// @param checkpoint Time of an intermediate fee-only checkpoint.
  /// @param firstRate Annual fee before the checkpoint, capped at 2%.
  /// @param secondRate Annual fee after the checkpoint, capped at 2%.
  function testFuzz_feeCheckpointsCannotWipeBBBeforeFiftyYears(uint256 elapsed, uint256 checkpoint, uint256 firstRate, uint256 secondRate) public {
    elapsed = bound(elapsed, 1, 50 * 365 days - 1);
    checkpoint = bound(checkpoint, 0, elapsed);
    firstRate = bound(firstRate, 0, 2000);
    secondRate = bound(secondRate, 0, 2000);
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, firstRate);
    vm.warp(block.timestamp + checkpoint);
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, secondRate);
    vm.warp(block.timestamp + elapsed - checkpoint);
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, secondRate);

    uint256 pendingFee = cdo.pendingManagementFees();
    uint256 savedNAV = cdo.lastNAVAA() + cdo.lastNAVBB();
    assertLe(pendingFee, savedNAV * 2000 * elapsed / 3153600000000);
    assertLt(pendingFee, savedNAV);
    vm.prank(owner);
    cdo.updateAccounting();
    assertEq(cdo.lastNAVBB(), 100 * UNIT - pendingFee / 10);
    assertGt(cdo.lastNAVBB(), 0);
    assertFalse(cdo.paused());
  }

  /// @notice An extreme fee-only BB wipe rejects a normal stop and requires explicit shutdown.
  function test_extremeManagementFeeWipeTriggersDefaultGuard() public {
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, 2000);
    _start();
    // At the maximum 2% annual rate, 50 uncheckpointed years consume the saved NAV.
    // Two units of interest round BB's AYS gain to zero while leaving AA positive.
    vm.warp(block.timestamp + 50 * 365 days);
    deal(address(asset), borrower, 2, true);
    vm.prank(borrower);
    asset.approve(address(cdo), 2);
    vm.prank(manager);
    vm.expectRevert(IdleCDOCreditVault.Default.selector);
    cdo.stopEpoch(10e18, 2);
    assertEq(cdo.lastNAVAA(), 900 * UNIT);
    assertEq(cdo.lastNAVBB(), 100 * UNIT);
    assertEq(cdo.pendingManagementFees(), 0);

    // The existing emergency flow can crystallize the wipe and keeps operations closed.
    vm.prank(owner);
    cdo.emergencyShutdown();
    vm.prank(manager);
    cdo.stopEpoch(10e18, 2);
    assertEq(cdo.lastNAVAA(), 2);
    assertEq(cdo.lastNAVBB(), 0);
    assertFalse(cdo.isEpochRunning());
    assertTrue(cdo.paused());
    assertFalse(cdo.allowAAWithdrawRequest());
    assertFalse(cdo.allowBBWithdrawRequest());
  }

  /// @notice After a BB wipe the first AA receipt earns the full fixed rate through settlement and claim.
  function test_firstAAWithdrawalAfterBBWipe() public {
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, 0);
    assertLt(cdo.trancheAPRSplitRatio(), 100000);
    _start();
    vm.warp(cdo.epochEndDate());
    vm.prank(manager);
    cdo.stopEpochWithDuration(10e18, 0, 365 days, 100 * UNIT);
    assertEq(cdo.lastNAVBB(), 0);
    assertEq(cdo.lastNAVAA(), 900 * UNIT);
    assertEq(cdo.trancheAPRSplitRatio(), 100000);

    // AA can fix its receipt before the owner restores operations.
    assertTrue(cdo.paused());
    assertTrue(cdo.allowAAWithdrawRequest());
    address aa = cdo.AATranche();
    vm.prank(alice);
    assertEq(cdo.requestWithdraw(100e18, aa), 110 * UNIT);

    vm.prank(owner);
    cdo.restoreOperations();
    _start();
    assertEq(cdo.expectedEpochInterest(), 80 * UNIT);
    uint256 cashDue = strategy.pendingWithdraws() + cdo.expectedEpochInterest();
    assertEq(cashDue, 190 * UNIT);
    vm.warp(cdo.epochEndDate());
    vm.prank(borrower);
    asset.approve(address(cdo), cashDue);
    uint256 beforePayment = asset.balanceOf(borrower);
    vm.prank(manager);
    cdo.stopEpoch(10e18, 0);
    assertEq(beforePayment - asset.balanceOf(borrower), cashDue);
    assertEq(cdo.lastNAVAA(), 880 * UNIT);

    uint256 beforeClaim = asset.balanceOf(alice);
    vm.prank(alice);
    cdo.claimWithdrawRequest();
    assertEq(asset.balanceOf(alice) - beforeClaim, 110 * UNIT);
  }

  /// @notice Single-tranche mid-epoch deposits settle their projected entitlement in cash and minted modes.
  /// @param minted Whether settlement mints interest and fees instead of pulling cash.
  /// @param withPerf Whether a 10% performance fee is also enabled.
  function testFuzz_midEpochDepositSettlesProjectedEntitlement(bool minted, bool withPerf) public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    vm.startPrank(owner);
    cdo.setFeeParams(owner, withPerf ? 10000 : 0, 0, 1000);
    cdo.setIsInterestMinted(minted);
    vm.stopPrank();
    _start();
    vm.warp(block.timestamp + 182.5 days);
    address tranche = cdo.AATranche();
    deal(address(asset), bob, 1000 * UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), 1000 * UNIT);
    uint256 mintedShares = cdo.depositDuringEpoch(1000 * UNIT, tranche);
    vm.stopPrank();
    _assertEpochFeeSettlement(0, minted);
    uint256 endingValue = mintedShares * cdo.tranchePrice(tranche) / 1e18;
    // Half-year deposit: $50 gross yield, a $5 management fee, and $4.50 additional performance fee when enabled.
    uint256 expected = withPerf ? 1040500000 : 1045000000;
    uint256 entitlement = mintedShares * cdo.lastNAVAA() / ERC20(tranche).totalSupply();
    assertApproxEqAbs(entitlement, expected, 2, "entrant entitlement changed at settlement");
    // A six-decimal stored price rounds down before being multiplied by the holder's shares.
    assertGe(entitlement, endingValue);
    assertLe(entitlement - endingValue, mintedShares / 1e18 + 1, "payout exceeds stored-price rounding bound");
    assertEq(cdo.pendingManagementFees(), 0);
  }

  /// @notice Implied prices use the same NAV-based fee allocation as actual settlement.
  function test_impliedPricesMatchBothTranchesAtSettlement() public {
    IdleCreditVaultImpliedPrice helper = new IdleCreditVaultImpliedPrice();
    _start();
    vm.warp(cdo.epochEndDate());
    uint256 aaPrice = helper.impliedVirtualPrice(cdo.AATranche());
    uint256 bbPrice = helper.impliedVirtualPrice(cdo.BBTranche());
    _stop(0);
    assertEq(cdo.priceAA(), aaPrice);
    assertEq(cdo.priceBB(), bbPrice);
  }

  /// @notice Fixed receipts charge no performance fee until projected interest exceeds management fees.
  function test_withdrawFeesAroundInterestBoundary() public {
    uint256[3] memory aprs = [uint256(0.5e18), 1e18, 1.5e18];
    uint256[3] memory receipts = [uint256(99500000), 100000000, 100450000];
    uint256[3] memory fees = [uint256(1000000), 1000000, 1050000];
    for (uint256 i; i < aprs.length; i++) {
      _deploy(false, 100000, 1000 * UNIT, 0);
      vm.prank(owner);
      cdo.setFeeParams(owner, 10000, 0, 1000);
      vm.prank(manager);
      strategy.setAprs(aprs[i], aprs[i]);
      // A $100 request owes $1 management fee; gross interest is $0.50, $1 or $1.50.
      address tranche = cdo.AATranche();
      vm.roll(block.number + 1);
      vm.prank(alice);
      assertEq(cdo.requestWithdraw(100e18, tranche), receipts[i]);
      assertEq(cdo.pendingWithdrawFees(), fees[i]);
      assertEq(strategy.pendingWithdraws(), receipts[i]);
      _start();
      _stop(0);
      vm.prank(alice);
      cdo.claimWithdrawRequest();
      assertEq(asset.balanceOf(alice), receipts[i], "claim changed the fixed receipt");
    }
  }

  /// @notice Negative net interest reduces the entrant's payout without diluting existing AA holders.
  function test_midEpochDepositWhenManagementFeesExceedInterest() public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    vm.prank(owner);
    cdo.setFeeParams(owner, 10000, 0, 2000);
    vm.prank(manager);
    strategy.setAprs(0.5e18, 0.5e18);
    _start();
    uint256 openingSupply = ERC20(cdo.AATranche()).totalSupply();
    vm.warp(block.timestamp + 182.5 days);
    deal(address(asset), bob, 1000 * UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), 1000 * UNIT);
    uint256 minted = cdo.depositDuringEpoch(1000 * UNIT, cdo.AATranche());
    vm.stopPrank();
    _stop(0);
    uint256 finalSupply = ERC20(cdo.AATranche()).totalSupply();
    // Existing capital pays $10 at entry and $9.90 at stop, earning $5 interest.
    // The entrant earns $2.50 and pays $10. Neither position owes a performance fee.
    assertEq(cdo.lastNAVAA(), 1977600000);
    assertApproxEqAbs(openingSupply * cdo.lastNAVAA() / finalSupply, 985100000, 1);
    assertApproxEqAbs(minted * cdo.lastNAVAA() / finalSupply, 992500000, 1);
    assertEq(asset.balanceOf(owner) + cdo.unclaimedFees(), 29900000);
    assertEq(cdo.pendingManagementFees(), 0);
  }

  /// @notice Implied prices fall below principal when management expenses exceed the epoch's yield.
  function test_impliedPricesIncludeManagementFeesAboveInterest() public {
    IdleCreditVaultImpliedPrice helper = new IdleCreditVaultImpliedPrice();
    vm.prank(owner);
    cdo.setFeeParams(owner, 10000, 0, 1000);
    vm.prank(manager);
    strategy.setAprs(0.5e18, 0.5e18);
    _start();
    vm.warp(cdo.epochEndDate());
    // AYS splits $5 yield 81/19, while the $10 fee follows the 90/10 capital ratio.
    uint256 aaPrice = helper.impliedVirtualPrice(cdo.AATranche());
    uint256 bbPrice = helper.impliedVirtualPrice(cdo.BBTranche());
    assertEq(aaPrice, 994500);
    assertEq(bbPrice, 999500);
    _stop(0);
    assertEq(cdo.priceAA(), aaPrice);
    assertEq(cdo.priceBB(), bbPrice);
    assertFalse(cdo.defaulted());
  }

  /// @notice Booked expenses affect projections exactly once whether allocated mid-epoch or at settlement.
  function test_impliedPricesMatchSettlementAcrossFeeCheckpointTiming() public {
    IdleCreditVaultImpliedPrice helper = new IdleCreditVaultImpliedPrice();
    for (uint256 mode; mode < 2; mode++) {
      _deploy(true, 100000, 900 * UNIT, 100 * UNIT);
      _start();
      vm.warp(block.timestamp + 182.5 days);
      vm.prank(owner);
      cdo.setFeeParams(owner, 0, 0, 2000);
      if (mode == 1) {
        vm.prank(owner);
        cdo.updateAccounting();
      }
      uint256 pendingFee = mode == 0 ? 5 * UNIT : 0;
      assertEq(cdo.pendingManagementFees(), pendingFee);
      vm.warp(cdo.epochEndDate());
      uint256 aaPrice = helper.impliedVirtualPrice(cdo.AATranche());
      uint256 bbPrice = helper.impliedVirtualPrice(cdo.BBTranche());
      assertEq(cdo.pendingManagementFees(), pendingFee, "price view changed pending fees");
      // The two half-years charge $5 and $9.95. The $14.95 expense follows NAV;
      // the $100 interest follows AYS, regardless of when the first fee is allocated.
      _stop(0);
      assertEq(cdo.lastNAVAA(), 967545000);
      assertEq(cdo.lastNAVBB(), 117505000);
      assertEq(asset.balanceOf(owner), 14950000);
      assertEq(cdo.priceAA(), aaPrice);
      assertEq(cdo.priceBB(), bbPrice);
      assertEq(cdo.pendingManagementFees(), 0);
    }
  }

  /// @notice A plain upgrade preserves allocated unpaid fees and accrues elapsed fees on the next deposit.
  function test_plainUpgradePreservesUnpaidAndElapsedFees() public {
    ITransparentUpgradeableProxy proxy = ITransparentUpgradeableProxy(address(cdo));
    address candidate = address(new IdleCDOEpochVariant());
    vm.warp(block.timestamp + 365 days);
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, 1000);
    // Emulate the legacy implementation, which had no fee-classification slot.
    vm.store(address(cdo), bytes32(uint256(243)), bytes32(0));
    assertEq(cdo.getContractValue(), 990 * UNIT);
    assertEq(cdo.lastNAVAA() + cdo.lastNAVBB(), 1000 * UNIT);
    // A normal legacy deposit accounts the previously booked fee BB-first.
    _deposit(bob, true, 100 * UNIT);
    assertEq(cdo.lastNAVAA(), 1000 * UNIT);
    assertEq(cdo.lastNAVBB(), 90 * UNIT);
    uint256 checkpoint = cdo.latestHarvestBlock();
    vm.warp(block.timestamp + 365 days);
    // Read-only preflight passes with both unpaid and elapsed, unbooked fees.
    assertEq(strategy.balanceOf(address(cdo)) - cdo.unclaimedFees(), cdo.lastNAVAA() + cdo.lastNAVBB());
    proxyAdmin.upgrade(proxy, candidate);
    assertEq(proxyAdmin.getProxyImplementation(proxy), candidate);
    assertEq(cdo.lastNAVAA(), 1000 * UNIT);
    assertEq(cdo.lastNAVBB(), 90 * UNIT);
    assertEq(cdo.unclaimedFees(), 10 * UNIT);
    assertEq(cdo.latestHarvestBlock(), checkpoint);
    assertEq(cdo.pendingManagementFees(), 0);
    _deposit(bob, true, 100 * UNIT);
    assertEq(cdo.lastNAVAA(), 1090 * UNIT);
    assertEq(cdo.lastNAVBB(), 89100000);
    assertEq(cdo.unclaimedFees(), 20900000);
    assertEq(cdo.pendingManagementFees(), 0);
  }

  /// @notice An AA-only vault can upgrade with unallocated legacy fees because AA bears the whole expense.
  function test_plainAAOnlyUpgradeAcceptsUnallocatedLegacyFees() public {
    _deploy(false, 100000, 1000 * UNIT, 0);
    vm.warp(block.timestamp + 365 days);
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, 1000);
    // Emulate booked legacy fees without the new classification slot or a NAV checkpoint.
    vm.store(address(cdo), bytes32(uint256(243)), bytes32(0));
    assertEq(cdo.lastNAVAA(), 1000 * UNIT);
    assertEq(cdo.lastNAVBB(), 0);
    assertEq(cdo.getContractValue(), 990 * UNIT);
    proxyAdmin.upgrade(ITransparentUpgradeableProxy(address(cdo)), address(new IdleCDOEpochVariant()));
    assertEq(cdo.unclaimedFees(), 10 * UNIT);
    assertEq(cdo.pendingManagementFees(), 0);
    assertEq(cdo.virtualPrice(cdo.AATranche()), 990000);
    // The next ordinary deposit charges the old $10 to AA once and adds $100 of principal.
    _deposit(bob, true, 100 * UNIT);
    assertEq(cdo.lastNAVAA(), 1090 * UNIT);
    assertEq(cdo.lastNAVBB(), 0);
    assertEq(cdo.unclaimedFees(), 10 * UNIT);
    assertEq(cdo.pendingManagementFees(), 0);
    assertFalse(cdo.paused());
    assertFalse(cdo.defaulted());
  }

  /// @notice A routine epoch stop leaves the vault ready for a plain upgrade with no migration action.
  function test_plainUpgradeAfterNormalEpochStop() public {
    _start();
    _stop(0);
    uint256 aaBefore = cdo.lastNAVAA();
    uint256 bbBefore = cdo.lastNAVBB();
    uint256 checkpoint = cdo.latestHarvestBlock();
    vm.warp(block.timestamp + 365 days);
    assertEq(strategy.balanceOf(address(cdo)) - cdo.unclaimedFees(), aaBefore + bbBefore);
    address candidate = address(new IdleCDOEpochVariant());
    proxyAdmin.upgrade(ITransparentUpgradeableProxy(address(cdo)), candidate);
    assertEq(cdo.lastNAVAA(), aaBefore);
    assertEq(cdo.lastNAVBB(), bbBefore);
    assertEq(cdo.latestHarvestBlock(), checkpoint);
    assertEq(cdo.pendingManagementFees(), 0);
    _deposit(bob, true, 100 * UNIT);
    assertEq(cdo.lastNAVAA(), 1062280000);
    assertEq(cdo.lastNAVBB(), 116820000);
    assertEq(cdo.unclaimedFees(), 10900000);
    assertEq(cdo.pendingManagementFees(), 0);
  }

  /// @notice Across capital ratios and durations, fees conserve NAV and cannot use BB as a loss buffer.
  /// @param aaAmount Initial senior capital in underlying units.
  /// @param bbAmount Initial junior capital in underlying units.
  /// @param rate Annual management fee in FULL_ALLOC units.
  /// @param elapsed Time until an ordinary deposit checkpoints fees.
  function testFuzz_managementExpensesConserveNAV(uint256 aaAmount, uint256 bbAmount, uint256 rate, uint256 elapsed) public {
    aaAmount = bound(aaAmount, 1, 1000000 * UNIT);
    bbAmount = bound(bbAmount, 1, 1000000 * UNIT);
    rate = bound(rate, 1, 2000);
    elapsed = bound(elapsed, 1, 365 days);
    _deploy(false, 100000, aaAmount, bbAmount);
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, rate);
    uint256 expectedFee = (aaAmount + bbAmount) * rate * elapsed / 3153600000000;
    uint256 bbFee = expectedFee * bbAmount / (aaAmount + bbAmount);
    vm.warp(block.timestamp + elapsed);
    // AA pays the final rounding unit, which can consume a one-unit AA position.
    // Deposit into BB so the test isolates fee allocation from minting into a wiped class.
    _deposit(bob, false, 1);
    assertEq(cdo.lastNAVAA(), aaAmount - (expectedFee - bbFee));
    assertEq(cdo.lastNAVBB(), bbAmount - bbFee + 1);
    assertEq(cdo.unclaimedFees(), expectedFee);
    assertEq(cdo.getContractValue(), cdo.lastNAVAA() + cdo.lastNAVBB());
    assertFalse(cdo.paused());
  }

  /// @notice Single-tranche fixed-rate vaults settle quoted interest before a loss and preserve LOSS-1 pro-rata split.
  /// @param minted Whether epoch interest is minted as strategy tokens rather than pulled in cash.
  /// @param withPerf Whether a 15% performance fee is charged on net interest.
  /// @param withMgmt Whether a 2% annual management fee accrues across the mid-epoch deposit checkpoint.
  /// @param withPending Whether an existing pending withdrawal receipt shares the loss pro rata.
  function testFuzz_singleTrancheLossAfterMidEpochDeposit(bool minted, bool withPerf, bool withMgmt, bool withPending) public {
    _deploy(false, 100000, 20_000_000 * UNIT, 0);
    vm.startPrank(owner);
    cdo.setFeeParams(owner, withPerf ? 15000 : 0, 0, withMgmt ? 2000 : 0);
    cdo.setIsInterestMinted(minted);
    vm.stopPrank();
    vm.startPrank(manager);
    cdo.setEpochParams(30 days, 5 days);
    strategy.setAprsWithBuffer(10e18, 30 days, 5 days);
    vm.stopPrank();

    address aa = cdo.AATranche();
    uint256 pendingBasis;
    if (withPending) {
      vm.prank(alice);
      pendingBasis = cdo.requestWithdraw(2_000_000e18, aa);
    }
    _start();

    // Deposit 5M one day before epoch end, triggering a mid-epoch management-fee checkpoint.
    vm.warp(cdo.epochEndDate() - 1 days);
    uint256 oldShares = ERC20(aa).totalSupply();
    deal(address(asset), bob, 5_000_000 * UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), 5_000_000 * UNIT);
    uint256 newShares = cdo.depositDuringEpoch(5_000_000 * UNIT, aa);
    vm.stopPrank();

    // Snapshot the zero-loss settled values to compare proportional entitlements and exact LOSS-1 basis.
    uint256 snap = vm.snapshot();
    vm.warp(cdo.epochEndDate());
    deal(address(asset), borrower, 50_000_000 * UNIT, true);
    vm.prank(borrower);
    asset.approve(address(cdo), type(uint256).max);
    vm.prank(manager);
    cdo.stopEpochWithDuration(10e18, 0, 30 days, 0);
    uint256 noLossNav = cdo.lastNAVAA();
    uint256 noLossTotalSupply = ERC20(aa).totalSupply();
    uint256 noLossOldVal = oldShares * noLossNav / noLossTotalSupply;
    uint256 noLossNewVal = newShares * noLossNav / noLossTotalSupply;
    assertTrue(vm.revertTo(snap));

    vm.warp(cdo.epochEndDate());
    deal(address(asset), borrower, 50_000_000 * UNIT, true);
    vm.prank(borrower);
    asset.approve(address(cdo), type(uint256).max);
    uint256 lossAmount = 1_000_000 * UNIT;
    vm.prank(manager);
    cdo.stopEpochWithDuration(10e18, 0, 30 days, lossAmount);
    assertFalse(cdo.defaulted());

    // LOSS-1: pending and active shares conserve the exact loss using the true settled active basis.
    uint256 expectedPendingLoss = pendingBasis == 0 ? 0 : lossAmount * pendingBasis / (noLossNav + pendingBasis);
    uint256 lossNav = cdo.lastNAVAA();
    assertEq(lossNav, noLossNav - (lossAmount - expectedPendingLoss), "active loss does not match true settled basis");
    assertEq(strategy.balanceOf(address(cdo)), lossNav + cdo.unclaimedFees(), "token backing violated");
    if (withPending) {
      uint256 expectedClaim = pendingBasis * ((pendingBasis - expectedPendingLoss) * 1e18 / pendingBasis) / 1e18;
      uint256 beforeClaim = asset.balanceOf(alice);
      vm.prank(alice);
      cdo.claimWithdrawRequest();
      assertEq(asset.balanceOf(alice) - beforeClaim, expectedClaim, "pending receipt haircut mismatched settled basis");
    }
    // Both cohorts retain the exact same ratio (lossNav / noLossNav) of their interest-inclusive entitlement.
    uint256 lossSupply = ERC20(aa).totalSupply();
    assertApproxEqAbs(oldShares * lossNav / lossSupply, noLossOldVal * lossNav / noLossNav, 2, "old cohort distorted");
    assertApproxEqAbs(newShares * lossNav / lossSupply, noLossNewVal * lossNav / noLossNav, 2, "entrant principal transferred");
  }

  /// @notice Cash loss preview matches settlement after carried fees and mid-epoch checkpoints, including full wipe.
  function test_cashLossPreviewMatchesSettlementAfterMidEpochCheckpointAndFullWipe() public {
    _deploy(false, 100000, 1_000 * UNIT, 0);
    vm.prank(owner);
    cdo.setFeeParams(owner, 20000, 0, 2000);

    // Carry unpaid management fees from epoch 1 (1% APR < 2% mgmt fee) so openingUnclaimedFees > 0.
    vm.prank(manager);
    strategy.setAprs(1e18, 1e18);
    _start();
    vm.warp(cdo.epochEndDate());
    deal(address(asset), borrower, 1_000 * UNIT, true);
    vm.prank(borrower);
    asset.approve(address(cdo), type(uint256).max);
    vm.prank(manager);
    cdo.stopEpoch(10e18, 0);
    uint256 carried = cdo.unclaimedFees();
    assertGt(carried, 0, "test requires carried opening fees");

    address aa = cdo.AATranche();
    vm.prank(alice);
    uint256 pendingBasis = cdo.requestWithdraw(200e18, aa);
    _start();
    assertEq(cdo.openingUnclaimedFees(), carried);

    // Mid-epoch deposit checkpoints first-half management fees into lastNAVAA.
    vm.warp(block.timestamp + 182.5 days);
    deal(address(asset), bob, 1_000 * UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), 1_000 * UNIT);
    cdo.depositDuringEpoch(1_000 * UNIT, aa);
    vm.stopPrank();
    uint256 firstHalfMgmt = cdo.unclaimedFees() - carried;
    assertGt(firstHalfMgmt, 0, "test requires mid-epoch management fee checkpoint");

    // Measure exact settled active NAV at zero loss, then verify the preview matches it to the wei.
    uint256 snap = vm.snapshot();
    vm.warp(cdo.epochEndDate());
    deal(address(asset), borrower, 10_000 * UNIT, true);
    vm.prank(borrower);
    asset.approve(address(cdo), type(uint256).max);
    vm.prank(manager);
    cdo.stopEpochWithDuration(10e18, 0, 365 days, 0);
    uint256 settledActiveBasis = cdo.lastNAVAA();
    assertTrue(vm.revertTo(snap));

    vm.warp(cdo.epochEndDate());
    // Checkpoint second-half management fees via owner update to inspect preview right before settlement.
    uint256 previewSnap = vm.snapshot();
    vm.prank(owner);
    cdo.setFeeParams(owner, 20000, 0, 2000);
    uint256 lossAmount = 500 * UNIT;
    (uint256 pendingToFund, uint256 activeLoss) = strategy.previewLossAdjustedWithdrawFunds(lossAmount);
    uint256 expectedPendingLoss = lossAmount * pendingBasis / (settledActiveBasis + pendingBasis);
    assertEq(pendingToFund, pendingBasis - expectedPendingLoss, "preview pending funding diverged from settled basis");
    assertEq(activeLoss, lossAmount - expectedPendingLoss, "preview active loss diverged from settled basis");
    assertTrue(vm.revertTo(previewSnap));

    // Exact full active-NAV loss with no pending receipts succeeds and keeps carried fees backed.
    _deploy(false, 100000, 1_000 * UNIT, 0);
    vm.prank(owner);
    cdo.setFeeParams(owner, 20000, 0, 2000);
    _start();
    vm.warp(block.timestamp + 182.5 days);
    aa = cdo.AATranche();
    deal(address(asset), bob, 1_000 * UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), 1_000 * UNIT);
    cdo.depositDuringEpoch(1_000 * UNIT, aa);
    vm.stopPrank();
    snap = vm.snapshot();
    vm.warp(cdo.epochEndDate());
    deal(address(asset), borrower, 10_000 * UNIT, true);
    vm.prank(borrower);
    asset.approve(address(cdo), type(uint256).max);
    vm.prank(manager);
    cdo.stopEpochWithDuration(10e18, 0, 365 days, 0);
    uint256 fullActiveBasis = cdo.lastNAVAA();
    assertTrue(vm.revertTo(snap));

    vm.warp(cdo.epochEndDate());
    deal(address(asset), borrower, 10_000 * UNIT, true);
    vm.prank(borrower);
    asset.approve(address(cdo), type(uint256).max);
    vm.prank(manager);
    cdo.stopEpochWithDuration(10e18, 0, 365 days, fullActiveBasis);
    assertFalse(cdo.defaulted());
    assertEq(cdo.lastNAVAA(), 0, "exact full active loss did not wipe AA");
    assertEq(cdo.priceAA(), 0, "exact full active loss did not zero AA price");
    assertEq(strategy.balanceOf(address(cdo)), cdo.unclaimedFees(), "carried fees lost backing");
  }

  /// @notice Multi-tranche (including wiped BB or BB-enabled), APR-zero, and BB-target mid-epoch deposits revert.
  function test_midEpochDepositRejectedForMultiTrancheApr0AndBB() public {
    // 1) Sherlock #11 primary PoC: 20M AA + 5M BB with AYS off (with BB enabled or disabled).
    _deploy(false, 70000, 20_000_000 * UNIT, 5_000_000 * UNIT);
    _start();
    vm.warp(cdo.epochEndDate() - 1 days);
    address aa = cdo.AATranche();
    deal(address(asset), bob, 5_000_000 * UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), 5_000_000 * UNIT);
    vm.expectRevert(NotAllowed.selector);
    cdo.depositDuringEpoch(5_000_000 * UNIT, aa);
    vm.stopPrank();
    vm.prank(owner);
    cdo.setBBDepositEnabled(false);
    vm.prank(bob);
    vm.expectRevert(NotAllowed.selector);
    cdo.depositDuringEpoch(5_000_000 * UNIT, aa);

    // 2) Sherlock #11 MIN_LIQUIDITY PoC: AA holding only 1,000 dead shares alongside 10M BB.
    _deploy(false, 70000, 1000 * UNIT, 10_000_000 * UNIT);
    aa = cdo.AATranche();
    vm.prank(alice);
    cdo.requestWithdraw(0, aa);
    _start();
    vm.warp(cdo.epochEndDate() - 1 days);
    deal(address(asset), bob, 100_000 * UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), 100_000 * UNIT);
    vm.expectRevert(NotAllowed.selector);
    cdo.depositDuringEpoch(100_000 * UNIT, aa);
    vm.stopPrank();

    // 3) Wiped BB tranche with BB deposits disabled still has BB supply and must reject mid-epoch deposits.
    _deploy(false, 70000, 1000 * UNIT, 100 * UNIT);
    aa = cdo.AATranche();
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, 0);
    _start();
    vm.warp(cdo.epochEndDate());
    vm.prank(manager);
    cdo.stopEpochWithDuration(10e18, 0, 365 days, 100 * UNIT);
    assertEq(cdo.lastNAVBB(), 0);
    assertGt(ERC20(cdo.BBTranche()).totalSupply(), 0);
    vm.startPrank(owner);
    cdo.setBBDepositEnabled(false);
    cdo.restoreOperations();
    vm.stopPrank();
    _start();
    vm.warp(block.timestamp + 1 days);
    deal(address(asset), bob, 100 * UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), 100 * UNIT);
    vm.expectRevert(NotAllowed.selector);
    cdo.depositDuringEpoch(100 * UNIT, aa);
    vm.stopPrank();

    // 4) AA-only vault with BB deposits enabled or APR zero or BB tranche target rejects mid-epoch deposits.
    _deploy(false, 100000, 1000 * UNIT, 0);
    aa = cdo.AATranche();
    address bb = cdo.BBTranche();
    vm.prank(owner);
    cdo.setBBDepositEnabled(true);
    _start();
    vm.warp(block.timestamp + 1 days);
    deal(address(asset), bob, 100 * UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), 100 * UNIT);
    vm.expectRevert(NotAllowed.selector);
    cdo.depositDuringEpoch(100 * UNIT, aa);
    vm.stopPrank();
    vm.prank(owner);
    cdo.setBBDepositEnabled(false);
    vm.prank(bob);
    vm.expectRevert(NotAllowed.selector);
    cdo.depositDuringEpoch(100 * UNIT, bb);

    _deploy(false, 100000, 1000 * UNIT, 0);
    aa = cdo.AATranche();
    vm.prank(manager);
    strategy.setAprs(0, 0);
    _start();
    vm.warp(block.timestamp + 1 days);
    deal(address(asset), bob, 100 * UNIT, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), 100 * UNIT);
    vm.expectRevert(NotAllowed.selector);
    cdo.depositDuringEpoch(100 * UNIT, aa);
    vm.stopPrank();
  }

  /// @notice Multi-tranche and BB-enabled vaults continue waiving active interest on explicit-loss stops.
  function test_nonSingleTrancheLossStopStillWaivesActiveInterest() public {
    _deploy(false, 70000, 20_000_000 * UNIT, 5_000_000 * UNIT);
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, 0);
    _start();
    vm.warp(cdo.epochEndDate());
    vm.prank(manager);
    cdo.stopEpochWithDuration(10e18, 0, 365 days, 1_000_000 * UNIT);
    assertFalse(cdo.defaulted());
    assertEq(cdo.lastEpochInterest(), 0);
    assertEq(cdo.lastNAVAA(), 20_000_000 * UNIT);
    assertEq(cdo.lastNAVBB(), 4_000_000 * UNIT);
  }

  /// @notice AA-only fixed-rate vaults reject below-quote overrides while allowing higher overrides pro rata.
  /// @param minted Whether active interest is minted instead of paid in cash.
  function testFuzz_singleTrancheInterestOverrideFloorAndHigherBonus(bool minted) public {
    _deploy(false, 100000, 20_000_000 * UNIT, 0);
    vm.startPrank(owner);
    cdo.setFeeParams(owner, 10000, 0, 0);
    cdo.setIsInterestMinted(minted);
    vm.stopPrank();
    vm.prank(manager);
    cdo.setEpochParams(30 days, 5 days);
    vm.prank(manager);
    strategy.setAprsWithBuffer(10e18, 30 days, 5 days);

    address aa = cdo.AATranche();
    uint256 oldShares = IERC20Detailed(aa).balanceOf(alice);
    _start();

    vm.warp(cdo.epochEndDate() - 1 days);
    uint256 entrantDeposit = 5_000_000 * UNIT;
    deal(address(asset), bob, entrantDeposit, true);
    vm.startPrank(bob);
    asset.approve(address(cdo), entrantDeposit);
    uint256 newShares = cdo.depositDuringEpoch(entrantDeposit, aa);
    vm.stopPrank();

    uint256 quoted = cdo.expectedEpochInterest();
    vm.warp(cdo.epochEndDate());
    deal(address(asset), borrower, 1_000_000 * UNIT, true);
    vm.prank(borrower);
    asset.approve(address(cdo), type(uint256).max);

    // Below-quote overrides are rejected on single-tranche fixed-rate vaults.
    vm.prank(manager);
    vm.expectRevert(NotAllowed.selector);
    cdo.stopEpoch(10e18, 2);
    vm.prank(manager);
    vm.expectRevert(NotAllowed.selector);
    cdo.stopEpoch(10e18, quoted - 1);

    // Measure exact quoted baseline settlement first.
    uint256 snap = vm.snapshot();
    vm.prank(manager);
    cdo.stopEpoch(10e18, 0);
    uint256 quotedNav = cdo.lastNAVAA();
    uint256 quotedSupply = IERC20Detailed(aa).totalSupply();
    uint256 quotedOld = oldShares * quotedNav / quotedSupply;
    uint256 quotedNew = newShares * quotedNav / quotedSupply;
    assertTrue(vm.revertTo(snap));

    // Higher override succeeds, preserves APR, and distributes the extra net yield pro rata.
    uint256 bonus = 50_000 * UNIT;
    vm.prank(manager);
    cdo.stopEpoch(10e18, quoted + bonus);
    assertFalse(cdo.defaulted());
    assertEq(strategy.unscaledApr(), 10e18);
    assertEq(cdo.lastEpochInterest(), (quoted + bonus) - (quoted + bonus) * 10000 / 100000);
    uint256 actualNav = cdo.lastNAVAA();
    uint256 actualSupply = IERC20Detailed(aa).totalSupply();
    uint256 actualOld = oldShares * actualNav / actualSupply;
    uint256 actualNew = newShares * actualNav / actualSupply;
    assertGt(actualOld, quotedOld, "incumbents should share higher override upside");
    assertGt(actualNew, quotedNew, "entrant should share higher override upside without principal loss");
    assertGt(actualNew, entrantDeposit, "entrant principal must be preserved");

    // Multi-tranche vaults (where mid-epoch deposits are disabled) still allow below-quote overrides.
    _deploy(false, 70000, 1_000 * UNIT, 1_000 * UNIT);
    vm.prank(owner);
    cdo.setFeeParams(owner, 0, 0, 0);
    _start();
    uint256 multiQuoted = cdo.expectedEpochInterest();
    vm.warp(cdo.epochEndDate());
    deal(address(asset), borrower, multiQuoted, true);
    vm.prank(borrower);
    asset.approve(address(cdo), multiQuoted);
    vm.prank(manager);
    cdo.stopEpoch(10e18, multiQuoted / 2);
    assertFalse(cdo.defaulted());
    assertEq(cdo.lastEpochInterest(), multiQuoted / 2);
  }
}

contract TestKeyringIdleWhitelist is Test {
  uint256 internal constant KEYRING_POLICY = 4;
  // RedStone lists this wallet at the pinned mainnet fork block.
  address internal constant SANCTIONS_ORACLE = 0x574Ad490fE8087B580DB227a8Ca7EfB7C19Dc8C4;
  address internal constant SANCTIONED_WALLET = 0x0004A76E39d33EDfeAc7FC3c8d3994f54428a0be;

  event SanctionsOracleChange(address indexed oldOracle, address indexed newOracle);

  /// @notice The constructor enables RedStone on Ethereum and denies a listed wallet on both eligibility paths.
  function testKeyringSanctionsScreening() external {
    KeyringIdleWhitelist adapter = _deployAdapter(SANCTIONED_WALLET);
    KeyringIdleWhitelist legacy = KeyringIdleWhitelist(adapter.keyring());
    assertEq(adapter.sanctionsOracle(), SANCTIONS_ORACLE, "mainnet sanctions oracle");
    RedStoneSanctionsOracle oracle = RedStoneSanctionsOracle(SANCTIONS_ORACLE);
    assertTrue(oracle.isSanctioned(SANCTIONED_WALLET), "RedStone fixture is unlisted");

    // The upstream whitelist grants access. The new adapter applies screening to both eligibility paths.
    assertTrue(legacy.checkCredential(KEYRING_POLICY, SANCTIONED_WALLET), "legacy listed wallet denied");
    assertFalse(adapter.checkCredential(KEYRING_POLICY, SANCTIONED_WALLET), "listed credentialed wallet allowed");
    adapter.setWhitelistStatus(SANCTIONED_WALLET, true);
    assertTrue(adapter.whitelist(SANCTIONED_WALLET));
    assertFalse(adapter.checkCredential(KEYRING_POLICY, SANCTIONED_WALLET), "listed whitelisted wallet allowed");

    address credentialed = makeAddr("unlisted credentialed lender");
    address granted = makeAddr("unlisted whitelisted lender");
    address outsider = makeAddr("unlisted uncredentialed lender");
    assertFalse(oracle.isSanctioned(credentialed));
    assertFalse(oracle.isSanctioned(granted));
    assertFalse(oracle.isSanctioned(outsider));

    vm.prank(legacy.admin());
    legacy.setWhitelistStatus(credentialed, true);
    assertTrue(legacy.checkCredential(KEYRING_POLICY, credentialed));
    assertTrue(adapter.checkCredential(KEYRING_POLICY, credentialed), "unlisted credentialed lender denied");
    assertFalse(legacy.checkCredential(KEYRING_POLICY, granted));
    adapter.setWhitelistStatus(granted, true);
    assertTrue(adapter.checkCredential(KEYRING_POLICY, granted), "unlisted whitelisted lender denied");
    assertFalse(legacy.checkCredential(KEYRING_POLICY, outsider));
    assertFalse(adapter.checkCredential(KEYRING_POLICY, outsider), "unlisted outsider allowed");
  }

  /// @notice Only the admin can replace or disable screening, and updates change wallet eligibility.
  function testKeyringAdminCanUpdateSanctionsOracle() external {
    KeyringIdleWhitelist adapter = _deployAdapter(SANCTIONED_WALLET);
    // The deployed Chainalysis oracle does not list this wallet at the pinned block.
    address replacementOracle = 0x40C57923924B5c5c5455c48D93317139ADDaC8fb;
    assertFalse(RedStoneSanctionsOracle(replacementOracle).isSanctioned(SANCTIONED_WALLET));
    assertFalse(adapter.checkCredential(KEYRING_POLICY, SANCTIONED_WALLET));

    vm.expectRevert(abi.encodeWithSelector(KeyringIdleWhitelist.NotAdmin.selector, SANCTIONED_WALLET));
    vm.prank(SANCTIONED_WALLET);
    adapter.setSanctionsOracle(address(0));
    assertEq(adapter.sanctionsOracle(), SANCTIONS_ORACLE);

    vm.expectEmit(true, true, false, false, address(adapter));
    emit SanctionsOracleChange(SANCTIONS_ORACLE, replacementOracle);
    adapter.setSanctionsOracle(replacementOracle);
    assertEq(adapter.sanctionsOracle(), replacementOracle);
    assertTrue(adapter.checkCredential(KEYRING_POLICY, SANCTIONED_WALLET));

    adapter.setSanctionsOracle(SANCTIONS_ORACLE);
    assertFalse(adapter.checkCredential(KEYRING_POLICY, SANCTIONED_WALLET));

    adapter.setSanctionsOracle(address(0));
    assertEq(adapter.sanctionsOracle(), address(0));
    assertTrue(adapter.checkCredential(KEYRING_POLICY, SANCTIONED_WALLET));
  }

  /// @notice The admin can enable screening on a chain where it starts disabled.
  function testKeyringAdminCanEnableSanctionsOnBase() external {
    vm.createSelectFork("base", 53_194_953);
    KeyringIdleWhitelist adapter = new KeyringIdleWhitelist(address(0), address(this));
    assertEq(adapter.sanctionsOracle(), address(0));
    adapter.setWhitelistStatus(SANCTIONED_WALLET, true);
    assertTrue(adapter.checkCredential(KEYRING_POLICY, SANCTIONED_WALLET));

    // Simulate a future registry deployment on Base.
    address baseOracle = makeAddr("Base sanctions oracle");
    vm.mockCall(
      baseOracle,
      abi.encodeWithSelector(RedStoneSanctionsOracle.isSanctioned.selector, SANCTIONED_WALLET),
      abi.encode(true)
    );
    adapter.setSanctionsOracle(baseOracle);
    assertEq(adapter.sanctionsOracle(), baseOracle);
    assertFalse(adapter.checkCredential(KEYRING_POLICY, SANCTIONED_WALLET));
  }

  /// @notice Blacklisting revokes a stored grant and overrides a valid underlying credential.
  function testKeyringBlacklistRevokesWhitelist() external {
    address credentialed = makeAddr("credentialed lender");
    KeyringIdleWhitelist adapter = _deployAdapter(credentialed);
    adapter.setWhitelistStatus(credentialed, true);
    assertTrue(adapter.whitelist(credentialed));
    assertTrue(adapter.checkCredential(KEYRING_POLICY, credentialed));

    vm.expectRevert(abi.encodeWithSelector(KeyringIdleWhitelist.NotAdmin.selector, credentialed));
    vm.prank(credentialed);
    adapter.setBlacklistStatus(credentialed, true);

    adapter.setBlacklistStatus(credentialed, true);
    assertTrue(adapter.blacklist(credentialed));
    assertFalse(adapter.whitelist(credentialed));
    assertFalse(adapter.checkCredential(KEYRING_POLICY, credentialed));

    adapter.setWhitelistStatus(credentialed, true);
    assertFalse(adapter.whitelist(credentialed));

    adapter.setBlacklistStatus(credentialed, false);
    assertFalse(adapter.blacklist(credentialed));
    assertFalse(adapter.whitelist(credentialed));
    assertTrue(adapter.checkCredential(KEYRING_POLICY, credentialed));
  }

  /// @notice Unflagged wallets retain the existing whitelist and Keyring credential results.
  function testKeyringPreservesUnflaggedEligibility() external {
    address credentialed = makeAddr("credentialed lender");
    KeyringIdleWhitelist adapter = _deployAdapter(credentialed);
    address lender = makeAddr("uncredentialed lender");
    assertFalse(adapter.whitelist(credentialed));
    assertTrue(adapter.checkCredential(KEYRING_POLICY, credentialed));
    assertFalse(adapter.checkCredential(KEYRING_POLICY, lender));

    adapter.setWhitelistStatus(lender, true);
    assertTrue(adapter.whitelist(lender));
    assertTrue(adapter.checkCredential(KEYRING_POLICY, lender));

    adapter.setWhitelistStatus(lender, false);
    assertFalse(adapter.whitelist(lender));
    assertFalse(adapter.checkCredential(KEYRING_POLICY, lender));
  }

  /// @dev Selects the mainnet fork for this test and grants the lender access through the deployed whitelist.
  /// @param credentialed The lender to authorize in the underlying whitelist.
  function _deployAdapter(address credentialed) private returns (KeyringIdleWhitelist) {
    vm.createSelectFork("mainnet", 26_290_277);
    KeyringIdleWhitelist legacy = KeyringIdleWhitelist(0x6a6A91c7c7C05f9f6B8bC9F6e5eA231e460450e3);
    vm.prank(legacy.admin());
    legacy.setWhitelistStatus(credentialed, true);
    return new KeyringIdleWhitelist(address(legacy), address(this));
  }
}
