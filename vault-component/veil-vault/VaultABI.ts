import { parseAbi } from "viem";

export const vaultAbi = parseAbi([
  "function taxToken() view returns (address)",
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
  "function closeEpoch(uint256 epochId)",
]);
