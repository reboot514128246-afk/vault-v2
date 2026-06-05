// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.0;

import "../lib/forge-std/src/Test.sol";
import {VaultV2} from "../src/VaultV2.sol";
import {MorphoMarketV1AdapterV2} from "../src/adapters/MorphoMarketV1AdapterV2.sol";
import {MorphoMarketV1AdapterV2Factory} from "../src/adapters/MorphoMarketV1AdapterV2Factory.sol";
import {ERC20Mock} from "./mocks/ERC20Mock.sol";
import {IMorpho, MarketParams, Id, Market} from "../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {IOracle} from "../lib/morpho-blue/src/interfaces/IOracle.sol";
import {OracleMock} from "../lib/morpho-blue/src/mocks/OracleMock.sol";
import {IVaultV2} from "../src/interfaces/IVaultV2.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IAdaptiveCurveIrm} from "../lib/morpho-blue-irm/src/adaptive-curve-irm/interfaces/IAdaptiveCurveIrm.sol";
import {MarketParamsLib} from "../lib/morpho-blue/src/libraries/MarketParamsLib.sol";

contract HiddenInterestMarketPoC is Test {
    using MarketParamsLib for MarketParams;

    VaultV2 vault;
    MorphoMarketV1AdapterV2 adapter;
    ERC20Mock loanToken;
    ERC20Mock collateralToken;
    IMorpho morpho;
    IAdaptiveCurveIrm irm;
    IOracle oracle;
    MarketParams marketParams;
    bytes32 marketId;

    address owner = makeAddr("owner");
    address allocator = makeAddr("allocator");
    address curator = makeAddr("curator");

    function setUp() public {
        address morphoOwner = makeAddr("MorphoOwner");
        morpho = IMorpho(deployCode("Morpho.sol", abi.encode(morphoOwner)));
        irm = IAdaptiveCurveIrm(deployCode("AdaptiveCurveIrm.sol", abi.encode(address(morpho))));
        oracle = new OracleMock();

        loanToken = new ERC20Mock(18);
        collateralToken = new ERC20Mock(18);

        marketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            irm: address(irm),
            oracle: address(oracle),
            lltv: 0.8 ether
        });

        vm.startPrank(morphoOwner);
        morpho.enableIrm(address(irm));
        morpho.enableLltv(0.8 ether);
        vm.stopPrank();

        morpho.createMarket(marketParams);
        marketId = Id.unwrap(marketParams.id());

        vault = new VaultV2(owner, address(loanToken));

        vm.startPrank(owner);
        vault.setCurator(curator);
        vm.stopPrank();

        vm.startPrank(curator);
        vault.submit(abi.encodeCall(IVaultV2.setIsAllocator, (allocator, true)));
        vault.setIsAllocator(allocator, true);

        MorphoMarketV1AdapterV2Factory factory = new MorphoMarketV1AdapterV2Factory(address(morpho), address(irm));
        adapter = MorphoMarketV1AdapterV2(factory.createMorphoMarketV1AdapterV2(address(vault)));

        vault.submit(abi.encodeCall(IVaultV2.addAdapter, (address(adapter))));
        vault.addAdapter(address(adapter));

        // Increase absolute caps
        vault.submit(abi.encodeCall(IVaultV2.increaseAbsoluteCap, (abi.encode("this", address(adapter)), type(uint128).max)));
        vault.increaseAbsoluteCap(abi.encode("this", address(adapter)), type(uint128).max);
        vault.submit(abi.encodeCall(IVaultV2.increaseAbsoluteCap, (abi.encode("collateralToken", marketParams.collateralToken), type(uint128).max)));
        vault.increaseAbsoluteCap(abi.encode("collateralToken", marketParams.collateralToken), type(uint128).max);
        vault.submit(abi.encodeCall(IVaultV2.increaseAbsoluteCap, (abi.encode("this/marketParams", address(adapter), marketParams), type(uint128).max)));
        vault.increaseAbsoluteCap(abi.encode("this/marketParams", address(adapter), marketParams), type(uint128).max);

        // Increase relative caps to WAD (100%)
        vault.submit(abi.encodeCall(IVaultV2.increaseRelativeCap, (abi.encode("this", address(adapter)), 1e18)));
        vault.increaseRelativeCap(abi.encode("this", address(adapter)), 1e18);
        vault.submit(abi.encodeCall(IVaultV2.increaseRelativeCap, (abi.encode("collateralToken", marketParams.collateralToken), 1e18)));
        vault.increaseRelativeCap(abi.encode("collateralToken", marketParams.collateralToken), 1e18);
        vault.submit(abi.encodeCall(IVaultV2.increaseRelativeCap, (abi.encode("this/marketParams", address(adapter), marketParams), 1e18)));
        vault.increaseRelativeCap(abi.encode("this/marketParams", address(adapter), marketParams), 1e18);
        vm.stopPrank();

        vm.prank(allocator);
        vault.setMaxRate(uint256(200e16) / 365 days);
    }

    function _overrideMarketTotalSupplyAssets(uint256 newTotalAssets) internal {
        bytes32 marketSlot = keccak256(abi.encode(marketId, uint256(3)));
        bytes32 currentSlotValue = vm.load(address(morpho), marketSlot);
        uint256 currentTotalSupplyShares = uint256(currentSlotValue) >> 128;
        bytes32 newSlotValue =
            bytes32((currentTotalSupplyShares << 128) | newTotalAssets);
        vm.store(address(morpho), marketSlot, newSlotValue);
    }

    function testHiddenInterestMarketReveal() public {
        uint256 amount = 1000e18;
        deal(address(loanToken), address(this), amount);
        loanToken.approve(address(vault), amount);
        vault.deposit(amount, address(this));

        // Start from non-zero assets to satisfy relative caps later if needed
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(marketParams), amount);

        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);

        // Deallocate all
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(marketParams), amount);

        // Manually inject hidden shares (1 wei of share)
        bytes32 supplySharesSlot = keccak256(abi.encode(marketId, uint256(5)));
        vm.store(address(adapter), supplySharesSlot, bytes32(uint256(1)));
        bytes32 positionSlot = keccak256(abi.encode(address(adapter), keccak256(abi.encode(marketId, uint256(2)))));
        vm.store(address(morpho), positionSlot, bytes32(uint256(1)));

        assertEq(adapter.marketIdsLength(), 0, "Market should be hidden");
        uint256 totalAssetsBase = vault.totalAssets();

        // Accrue interest: 1 wei of share worth 100e18 assets
        _overrideMarketTotalSupplyAssets(1e26);
        bytes32 marketSlot = keccak256(abi.encode(marketId, uint256(3)));
        vm.store(address(morpho), marketSlot, bytes32((uint256(0) << 128) | 1e26));

        assertEq(vault.totalAssets(), totalAssetsBase, "Total assets should still be base");

        // Reveal
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(marketParams), 0);

        assertEq(adapter.marketIdsLength(), 1, "Market should be revealed");

        // Wait to allow jump recognition
        skip(365 days);

        uint256 revealedAssets = vault.totalAssets();
        console.log("Vault totalAssets after reveal:", revealedAssets);
        assertGt(revealedAssets, totalAssetsBase, "Assets should have jumped significantly");
    }
}
