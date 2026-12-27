// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title FlapTypes
/// @notice Minimal, self-written declarations of the Flap Pool Launch Portal ABI
///         (struct layouts are the deployed Portal's public ABI; field order is normative).
///         Written for VeilVault from the public protocol documentation. No upstream
///         example code is imported or copied into this project.

enum FeeSlotType {
    NONE,
    DEFLATION,
    LP_BPS,
    MARKETING,
    VAULT,
    DIVIDEND
}

struct FeeConfig {
    FeeSlotType feeType;
    uint16 bps;
    bytes configData;
}

struct FeeConfigVault {
    address vaultFactory;
    bytes vaultData;
}

struct CreateTaxTokenParams {
    string name;
    string symbol;
    string meta;
    uint256 totalSupply;
    bytes32 salt;
    address quoteToken;
    uint8 dexId;
    uint256 poolQuote;
    uint256 poolToken;
    uint16 buyTaxRate;
    uint16 sellTaxRate;
    uint32 taxDuration;
    uint32 antiFarmerDuration;
    FeeConfig[] feeConfigs;
    uint8 antiSniperMode;
    uint32 exemptWindow;
    address[] exemptAddrs;
    uint256 creatorBuyQuote;
    bytes32 extensionID;
    bytes extensionData;
    address commissionReceiver;
}

struct CreatorBuyParams {
    uint256 minOutputAmount;
    bytes permitData;
}

enum DistributionTarget {
    NONE,
    EXPLICIT,
    VAULT
}

struct Distribution {
    DistributionTarget target;
    address strategy;
    uint128 amount;
    bytes configData;
}

struct LauncherRecord {
    address launcherFactory;
}

/// @notice Portal creation-floor precheck params (docs.flap.sh Build an Indexer;
///         ABI verified live against chain-97 Portal 2026-12-25).
struct GraduationFloorParams {
    address quoteToken;
    uint256 quotePriceUsd;
    uint256 poolQuote;
    uint256 poolToken;
    uint256 totalSupply;
    address vaultFactory;
}

struct GraduationFloorResult {
    bool meetsFloor;
    uint256 floorUsdWad;
    uint256 quoteUsdWad;
    uint256 multiplierBps;
    bool meetsCreateFloor;
    uint256 createFloorUsdWad;
}

/// @notice The Portal calls VeilVault's launcher / factories make or answer.
interface IPortal {
    function SALT_LOCK_FEE() external view returns (uint256);
    function lockSalt(bytes32 salt, uint8 kind) external payable;
    function launchTaxTokenV2(
        CreateTaxTokenParams calldata p,
        Distribution calldata distribution,
        CreatorBuyParams calldata creatorBuy
    ) external payable returns (address token, address pool);
    function newLauncher(address launcherFactory, bytes calldata data) external payable returns (address launcher);
    function getLauncher(address launcher) external view returns (LauncherRecord memory record);
    function getLaunchVault(address token) external view returns (address vault, address vaultFactory);
    function launchQuoteConfig(uint8 kind, address quoteToken) external view returns (bool enabled, uint256 quotePriceUsd);
    function graduationFloorV2(GraduationFloorParams calldata params) external view returns (GraduationFloorResult memory);
}

// ---- UI schema structs (Flap renders forms/panels from these) ----

struct FieldDescriptor {
    string name;
    string fieldType;
    string description;
    uint8 decimals;
}

struct VaultDataSchema {
    string description;
    FieldDescriptor[] fields;
    bool isArray;
}

struct LauncherDataSchema {
    string description;
    FieldDescriptor[] fields;
    bool isArray;
}

struct ApproveAction {
    string tokenType;
    string amountFieldName;
}

struct VaultMethodSchema {
    string name;
    string description;
    FieldDescriptor[] inputs;
    FieldDescriptor[] outputs;
    ApproveAction[] approvals;
    bool isInputArray;
    bool isOutputArray;
    bool isWriteMethod;
}

struct VaultUISchema {
    string vaultType;
    string description;
    VaultMethodSchema[] methods;
}

struct FactoryPolicy {
    string target;
    string operator;
    bytes value;
    string description;
}

/// @notice Small string helpers for description() rendering.
library Str {
    function toString(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        uint256 digits;
        uint256 t = v;
        while (t != 0) {
            ++digits;
            t /= 10;
        }
        bytes memory b = new bytes(digits);
        while (v != 0) {
            b[--digits] = bytes1(uint8(48 + (v % 10)));
            v /= 10;
        }
        return string(b);
    }

    function toHex(address a) internal pure returns (string memory) {
        bytes memory b = new bytes(42);
        b[0] = "0";
        b[1] = "x";
        uint160 v = uint160(a);
        for (uint256 i = 41; i >= 2; --i) {
            uint8 nib = uint8(v & 0xf);
            b[i] = bytes1(nib < 10 ? 48 + nib : 87 + nib);
            v >>= 4;
            if (i == 2) break;
        }
        return string(b);
    }

    /// @dev Minimal JSON string escaping for user-supplied name/symbol.
    function escapeJson(string memory s) internal pure returns (string memory) {
        bytes memory inB = bytes(s);
        bytes memory outB = new bytes(inB.length * 2);
        uint256 j;
        for (uint256 i = 0; i < inB.length; ++i) {
            bytes1 c = inB[i];
            if (c == '"' || c == "\\") {
                outB[j++] = "\\";
                outB[j++] = c;
            } else if (uint8(c) < 0x20) {
                outB[j++] = " ";
            } else {
                outB[j++] = c;
            }
        }
        assembly {
            mstore(outB, j)
        }
        return string(outB);
    }
}

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
    function allowance(address owner, address spender) external view returns (uint256);
    function decimals() external view returns (uint8);
}
