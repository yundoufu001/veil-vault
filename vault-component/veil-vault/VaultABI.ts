import { parseAbi } from "viem";

export const vaultAbi = parseAbi([
  "function taxToken() view returns (address)",
  "function launcher() view returns (address)",
  "function claimWindow() view returns (uint256)",
  "function quoteToken() view returns (address)",
  "function operator() view returns (address)",
  "function guardian() view returns (address)",
  "function epochCount() view returns (uint256)",
  "function unallocated() view returns (uint256)",
  "function totalClaimed() view returns (uint256)",
  "function accounted() view returns (uint256)",
  "function epochs(uint256 epochId) view returns (bytes32 root, bytes32 dataHash, uint256 denomination, uint256 leafCount, uint256 claimedCount, uint256 claimStart, uint256 deadline, bool closed)",
  "function nullifierUsed(bytes32 nullifier) view returns (bool)",
  "function nullifierOf(uint256 epochId, address ephemeral) view returns (bytes32)",
  "function claimDigest(uint256 epochId, address stealthRecipient) view returns (bytes32)",
  "function claim(uint256 epochId, address ephemeral, address stealthRecipient, bytes32[] proof, bytes signature)",
  "function sync() returns (uint256 delta)",
  "function rotateOperator(address newOperator)",
  "function rotateGuardian(address newGuardian)",
  "function pendingGuardian() view returns (address)",
  "function acceptGuardian()",
  "function ephemeralClaimed(address ephemeral) view returns (bool)",
  "function stealthClaimed(address stealth) view returns (bool)",
  "function closeEpoch(uint256 epochId)",
  "function emergencyCloseEpoch(uint256 epochId)",
  "function cancelGuardianRotation()",
  "function minDenomination() view returns (uint256)",
  "function MAX_LEAVES() view returns (uint256)",
  "function domainSeparator() view returns (bytes32)",
  "function veilStorageLayout() view returns (bytes32)",
  "function chainNow() view returns (uint256)",
  "event VaultInitialized(address indexed taxToken, address quoteToken, address indexed launcher, address indexed operator, address guardian, uint256 claimWindow)",
  "event RevenueShortfall(uint256 shortfall, uint256 unallocated, uint256 reserveShortfall)",
  "event RevenueSynced(uint256 delta, uint256 unallocated)",
  "event EpochOpened(uint256 indexed epochId, bytes32 root, bytes32 dataHash, uint256 denomination, uint256 leafCount, uint256 claimStart, uint256 deadline)",
  "event Claimed(uint256 indexed epochId, address stealthRecipient, uint256 denomination)",
]);

// BUG-HUNT-17C: provenance reads on the vault's launcher. The factory
// binding must come from chain (launcher.vaultFactory()), not from a
// host-supplied string a clone-vault page can simply echo back.
export const launcherAbi = parseAbi([
  "function vaultFactory() view returns (address)",
  "function token() view returns (address)",
  "function hub() view returns (address)",
  "function creator() view returns (address)",
]);
