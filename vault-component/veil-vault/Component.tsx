"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import type { Address, VaultComponentProps } from "@/src/sdk";
import {
  ZERO_ADDRESS,
  erc20Abi,
  formatTokenAmount,
  handleTxError,
  isValidAddress,
  readTaxVaultHostContext,
  useFlapSdk,
} from "@/src/sdk";
import { Activity, ArrowRight, ShieldCheck, Wallet } from "lucide-react";
import { AddressLink, Alert, Button, Card, CardContent, CardHeader, CardTitle, DetailTile, Input, Metric, StatusBadge, TxButton } from "@/src/ui";
import type { TxButtonState } from "@/src/ui";
import { encodeAbiParameters, encodePacked, keccak256 } from "viem";
import { launcherAbi, vaultAbi } from "./VaultABI";

type EpochTuple = readonly [string, string, bigint, bigint, bigint, bigint, bigint, boolean];
type ActionKey = "claim" | "sync";

// --- Binding assertions (BUG-HUNT-10 High / clone-vault defence) ---
// These constants mirror manifest.json match.bindings[0] for this artifact.
// They MUST be updated together with manifest.json on every redeploy:
// a stale constant here disables claim (fail-closed), it never silently
// blesses a different factory/token.
// NOTE on material wording: manifest tokenAddresses is only a package
// proof input, not by itself a production binding guarantee. The token
// check below is an extra component-side assertion for this deployment,
// not a claim that the manifest alone binds production vaults.
const EXPECTED_CHAIN_ID = 97;
const EXPECTED_FACTORY_ADDRESS = "0x8490635B42196b2F46901F6C812902B6C4B7e09f";
const EXPECTED_PROOF_TOKEN_ADDRESSES = ["0x36c5e426DBAd5b9f7BcFcD84F260Fa90898e7777"];
// BUG-HUNT-17C: pin the vault itself, like factory/token above. The
// vault check previously stayed "unverified" while claim remained
// enabled, and factory/token checks compared host-supplied strings:
// a clone vault (anyone can deploy a beacon proxy over the real
// beacon, initialize it with the real taxToken and attacker
// operator/guardian) passed binding with no mismatch, harvesting the
// ephemeral->stealth link from a claim signed against the clone.
// This artifact is already deployment-pinned (chain/factory/token);
// the vault pin completes it. Update with manifest on every redeploy.
const EXPECTED_VAULT_ADDRESS = "0x8e7dE1270d957300FeA6C5fEa33a52B2913Dbe99";
// Declared in manifest externalContracts (read-only provenance reads).
const EXPECTED_LAUNCHER_ADDRESS = "0x4cFbFae9650708eFeaA8844aF9328f927C2B9B92";

type EpochPhase = "none" | "challenge" | "open" | "closed" | "ended" | "exhausted";
type EpochInfo = { denomination: bigint; leafCount: bigint; claimedCount: bigint; claimStart: bigint; deadline: bigint; closed: boolean };

function phaseOf(epoch: EpochInfo | undefined, nowSeconds: number): EpochPhase {
  if (!epoch) return "none";
  if (epoch.closed) return "closed";
  if (epoch.leafCount > 0n && epoch.claimedCount >= epoch.leafCount) return "exhausted";
  if (BigInt(nowSeconds) < epoch.claimStart) return "challenge";
  if (BigInt(nowSeconds) > epoch.deadline) return "ended";
  return "open";
}

// Flap Vault UI discipline: every button is phase-gated and unavailable
// actions stay rendered but disabled (never hidden).
function isActionAvailableForPhase(action: ActionKey, phase: EpochPhase): boolean {
  if (action === "claim") return phase === "open";
  // sync() is permissionless revenue accounting, independent of epoch phase.
  return true;
}

// BUG-HUNT-16C: token symbols are attacker-chosen strings (creator-chosen
// quote / clone vault) rendered next to amounts. Bidi controls
// (U+202A-202E overrides, U+2066-2069 isolates -- Trojan Source class),
// zero-width/format chars, C0/C1 controls and Unicode tag chars can
// visually reorder or spoof the amount line; unbounded length breaks
// layout. Strip them by code point and cap at 16 chars.
function sanitizeDisplaySymbol(raw: string | null | undefined, fallback = "quote"): string {
  const cleaned = [...(raw ?? "")]
    .filter((ch) => {
      const cp = ch.codePointAt(0) ?? 0;
      return !(
        cp < 0x20 || (cp >= 0x7f && cp <= 0x9f) || cp === 0x61c ||
        (cp >= 0x200b && cp <= 0x200f) || (cp >= 0x202a && cp <= 0x202e) ||
        (cp >= 0x2060 && cp <= 0x2064) || (cp >= 0x2066 && cp <= 0x2069) ||
        cp === 0xfeff || (cp >= 0xe0000 && cp <= 0xe007f)
      );
    })
    .join("")
    .trim();
  // Cap by code point, not UTF-16 unit, so a surrogate pair is never split.
  return cleaned ? [...cleaned].slice(0, 16).join("") : fallback;
}

function sameAddress(a: string | null | undefined, b: string | null | undefined): boolean {
  return Boolean(a && b && a.toLowerCase() === b.toLowerCase());
}

type BindingStatus = "verified" | "mismatch" | "unverified";
interface BindingCheck { key: string; status: BindingStatus; expected: string; actual: string; }

// Local recomputation of VeilVault.claimDigest so the preview never has to
// trust an RPC/host-supplied digest. BUG-HUNT-13C: EIP-712 typed data
// (domain VeilVault/1, Claim(epochId, stealthRecipient)); wallets render
// the fields via eth_signTypedData_v4 instead of a bare hash. Legacy
// personal_sign digests do not verify against this version.
function computeClaimDigest(vault: string, epochId: bigint, stealth: string): string {
  const hashText = (text: string) => keccak256(encodePacked(["string"], [text]));
  const domainSeparator = keccak256(
    encodeAbiParameters(
      [{ type: "bytes32" }, { type: "bytes32" }, { type: "bytes32" }, { type: "uint256" }, { type: "address" }],
      [
        hashText("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
        hashText("VeilVault"),
        hashText("1"),
        BigInt(EXPECTED_CHAIN_ID),
        vault as Address,
      ],
    ),
  );
  const structHash = keccak256(
    encodeAbiParameters(
      [{ type: "bytes32" }, { type: "uint256" }, { type: "address" }],
      [hashText("Claim(uint256 epochId,address stealthRecipient)"), epochId, stealth as Address],
    ),
  );
  return keccak256(encodePacked(["bytes2", "bytes32", "bytes32"], ["0x1901", domainSeparator, structHash]));
}

interface VaultSnapshot {
  taxToken: Address | null;
  launcher: Address | null;
  launcherFactory: Address | null;
  launcherToken: Address | null;
  quoteToken: Address;
  quoteSymbol: string;
  quoteDecimals: number;
  operator: Address;
  guardian: Address;
  epochCount: bigint;
  unallocated: bigint;
  totalClaimed: bigint;
  epoch?: EpochInfo;
}

function formatDateTime(timestamp?: bigint) {
  if (!timestamp || timestamp <= 0n) return "-";
  return new Date(parseInt(timestamp.toString(), 10) * 1000).toLocaleString(undefined, { timeZoneName: "short" });
}

export default function VeilVault(_props: VaultComponentProps) {
  const sdk = useFlapSdk();
  const { context, i18n } = sdk;
  const t = i18n.t;
  const host = readTaxVaultHostContext(context.host);
  const [snapshot, setSnapshot] = useState<VaultSnapshot | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loadFailed, setLoadFailed] = useState(false);
  const [activeAction, setActiveAction] = useState<ActionKey | null>(null);
  const [txState, setTxState] = useState<TxButtonState>("idle");
  const [epochIdInput, setEpochIdInput] = useState("");
  const [ephemeral, setEphemeral] = useState("");
  const [stealth, setStealth] = useState("");
  const [proofInput, setProofInput] = useState("");
  const [signature, setSignature] = useState("");
  const [now, setNow] = useState(() => Date.now());
  // BUG-HUNT-14C: chain-time anchor. Phase/claim gating must not use
  // the viewer's clock (fast clock enables claim in challenge -> revert
  // + gas; slow clock hides an open window). chainNow() is read with
  // each load and ticked locally from the anchor; pre-chainNow vaults
  // fall back to local time.
  const [chainAnchor, setChainAnchor] = useState<{ chainSeconds: number; localMs: number } | null>(null);
  const [previewConfirmed, setPreviewConfirmed] = useState(false);
  const [claimEpoch, setClaimEpoch] = useState<{ id: bigint; info: EpochInfo } | null>(null);
  const [onChainDigest, setOnChainDigest] = useState<string | null>(null);
  const claimEpochSeqRef = useRef(0);
  const resetTimerRef = useRef<number | null>(null);
  const loadSeqRef = useRef(0); // BUG-HUNT-7: drop out-of-order read responses

  useEffect(() => {
    const timer = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(timer);
  }, []);

  const marketPhase = host.marketPhase;
  const marketPhaseLabel =
    marketPhase === "internal-market"
      ? t("states.marketPhaseInternal")
      : marketPhase === "dex-listed"
        ? t("states.marketPhaseDexListed")
        : t("states.marketPhaseUnknown");
  const riskLevel = host.vaultInfo?.riskLevel ?? host.taxInfo?.vaultInfo?.riskLevel ?? null;
  const riskLabel =
    riskLevel === 1
      ? t("states.riskLow")
      : riskLevel === 2
        ? t("states.riskLowMedium")
        : riskLevel === 3
          ? t("states.riskMedium")
          : riskLevel === 4
            ? t("states.riskHigh")
            : riskLevel === 0
              ? t("states.riskUnverified")
              : t("states.riskMissing");
  const riskTone = riskLevel === null || riskLevel === 0 || riskLevel >= 4 ? "danger" : riskLevel >= 3 ? "warning" : "success";
  const wrongNetwork = sdk.wallet.isWrongNetwork;
  const nowSeconds = chainAnchor
    ? chainAnchor.chainSeconds + Math.max(0, Math.floor((now - chainAnchor.localMs) / 1000))
    : Math.floor(now / 1000);
  const epoch = snapshot?.epoch;
  const epochStatus = !snapshot
    ? t("states.loading")
    : !epoch
      ? t("states.noEpoch")
      : epoch.closed
        ? t("states.closed")
        : epoch.leafCount > 0n && epoch.claimedCount >= epoch.leafCount
          ? t("states.exhausted")
          : BigInt(nowSeconds) < epoch.claimStart
            ? t("states.challenge")
            : BigInt(nowSeconds) > epoch.deadline
              ? t("states.ended")
              : t("states.claimsOpen");
  // claimsOpen is bound to the epochId in the form: claimEpoch is re-read
  // whenever epochIdInput changes (see effect below), and a stale read for
  // a different id counts as phase "none" so claim stays disabled.
  const selectedEpochId = (() => {
    const raw = epochIdInput.trim();
    if (!/^[0-9]+$/.test(raw)) return null; // BigInt() would accept 0x../+1
    const v = BigInt(raw);
    return v > 0n && v < 2n ** 256n ? v : null;
  })();
  const claimPhase: EpochPhase =
    claimEpoch && selectedEpochId !== null && claimEpoch.id === selectedEpochId ? phaseOf(claimEpoch.info, nowSeconds) : "none";
  const claimsOpen = isActionAvailableForPhase("claim", claimPhase);

  const loadData = useCallback(async () => {
    const seq = ++loadSeqRef.current;
    const [taxToken, launcher, quoteToken, operator, guardian, epochCount, unallocated, totalClaimed] = await Promise.all([
      sdk.readContract<Address>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "taxToken" }).catch(() => null),
      sdk.readContract<Address>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "launcher" }).catch(() => null),
      sdk.readContract<Address>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "quoteToken" }),
      sdk.readContract<Address>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "operator" }),
      sdk.readContract<Address>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "guardian" }),
      sdk.readContract<bigint>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "epochCount" }),
      sdk.readContract<bigint>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "unallocated" }),
      sdk.readContract<bigint>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "totalClaimed" }),
    ]);
    // 17C: factory provenance from chain via the vault's launcher,
    // not the host-supplied factoryAddress string.
    // Only read provenance from the pinned launcher (the manifest-declared
    // external contract) and only when this vault actually points at it;
    // reading it for a clone vault would report the real launcher's
    // factory as if it described the clone.
    const [launcherFactory, launcherToken] = launcher && sameAddress(launcher, EXPECTED_LAUNCHER_ADDRESS)
      ? await Promise.all([
          sdk.readContract<Address>({ contract: "vault", address: EXPECTED_LAUNCHER_ADDRESS as Address, abi: launcherAbi, functionName: "vaultFactory" }).catch(() => null),
          sdk.readContract<Address>({ contract: "vault", address: EXPECTED_LAUNCHER_ADDRESS as Address, abi: launcherAbi, functionName: "token" }).catch(() => null),
        ])
      : [null, null];
    const [quoteSymbol, quoteDecimals] =
      quoteToken !== ZERO_ADDRESS
        ? await Promise.all([
            sdk.readContract<string>({ contract: "token", address: quoteToken, abi: erc20Abi, functionName: "symbol" }).catch(() => "quote"),
            // No silent 18 fallback (BUG-HUNT-12B): wrong decimals
            // mis-scale every displayed amount by 10^(18-d). A failed
            // decimals read fails the whole load; stale/loading state
            // is honest, a wrong amount is not.
            sdk.readContract<number>({ contract: "token", address: quoteToken, abi: erc20Abi, functionName: "decimals" }),
          ])
        : ["BNB", 18];
    const epochTuple =
      epochCount > 0n
        ? await sdk.readContract<EpochTuple>({
            contract: "vault",
            address: context.vaultAddress,
            abi: vaultAbi,
            functionName: "epochs",
            args: [epochCount],
          })
        : undefined;
    const chainNow = await sdk
      .readContract<bigint>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "chainNow" })
      .catch(() => null);
    if (seq !== loadSeqRef.current) return;
    setLoadFailed(false);
    if (chainNow !== null) setChainAnchor({ chainSeconds: Number(chainNow), localMs: Date.now() });
    setSnapshot({
      taxToken,
      launcher,
      launcherFactory,
      launcherToken,
      quoteToken,
      quoteSymbol,
      quoteDecimals,
      operator,
      guardian,
      epochCount,
      unallocated,
      totalClaimed,
      epoch: epochTuple
        ? {
            denomination: epochTuple[2],
            leafCount: epochTuple[3],
            claimedCount: epochTuple[4],
            claimStart: epochTuple[5],
            deadline: epochTuple[6],
            closed: epochTuple[7],
          }
        : undefined,
    });
    setEpochIdInput((current) => (current.trim() ? current : epochCount > 0n ? epochCount.toString() : ""));
  }, [context.vaultAddress, sdk]);

  useEffect(() => {
    // A failed load must surface as an error state, not eternal "loading":
    // stale/absent amounts are honest only when labelled as unread.
    void loadData().catch(() => setLoadFailed(true));
    const timer = setInterval(() => {
      void loadData().catch(() => setLoadFailed(true));
    }, 15000);
    return () => clearInterval(timer);
  }, [loadData, sdk.refetchNonce]);

  useEffect(() => {
    return () => {
      if (resetTimerRef.current !== null) window.clearTimeout(resetTimerRef.current);
    };
  }, []);

  // Re-read the selected epoch whenever epochId changes (and periodically),
  // so phase gating / claimsOpen always describe the epoch being claimed.
  useEffect(() => {
    if (selectedEpochId === null) { setClaimEpoch(null); return; }
    const read = () => {
      const seq = ++claimEpochSeqRef.current;
      void sdk
        .readContract<EpochTuple>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "epochs", args: [selectedEpochId] })
        .then((tuple) => {
          if (seq !== claimEpochSeqRef.current) return;
          // root == 0 means the epoch does not exist on-chain.
          if (!tuple[0] || /^0x0{64}$/.test(tuple[0])) { setClaimEpoch(null); return; }
          setClaimEpoch({ id: selectedEpochId, info: { denomination: tuple[2], leafCount: tuple[3], claimedCount: tuple[4], claimStart: tuple[5], deadline: tuple[6], closed: tuple[7] } });
        })
        .catch(() => { if (seq === claimEpochSeqRef.current) setClaimEpoch(null); });
    };
    read();
    const timer = setInterval(read, 15000);
    return () => clearInterval(timer);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [epochIdInput, context.vaultAddress, sdk, sdk.refetchNonce]);

  // A host-side vault/chain switch must not inherit a confirmation (or a
  // pasted signature) made for the previous vault's digest.
  useEffect(() => {
    setPreviewConfirmed(false);
    setSignature("");
  }, [context.vaultAddress, context.chainId]);

  const stealthValid = isValidAddress(stealth.trim()) && stealth.trim() !== ZERO_ADDRESS;
  const ephemeralValid = isValidAddress(ephemeral.trim()) && ephemeral.trim() !== ZERO_ADDRESS;
  const localDigest =
    selectedEpochId !== null && stealthValid && context.vaultAddress
      ? (() => { try { return computeClaimDigest(context.vaultAddress, selectedEpochId, stealth.trim()); } catch { return null; } })()
      : null;

  // Cross-check the locally computed digest against the vault's own
  // claimDigest() read; a disagreement disables claim (fake-RPC defence).
  useEffect(() => {
    if (selectedEpochId === null || !stealthValid) { setOnChainDigest(null); return; }
    setOnChainDigest(null); // never compare against a previous input's digest
    let cancelled = false;
    void sdk
      .readContract<string>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "claimDigest", args: [selectedEpochId, stealth.trim() as Address] })
      .then((digest) => { if (!cancelled) setOnChainDigest(String(digest)); })
      .catch(() => { if (!cancelled) setOnChainDigest(null); });
    return () => { cancelled = true; };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [epochIdInput, stealth, context.vaultAddress, sdk, sdk.refetchNonce]);
  const digestMismatch = Boolean(localDigest && onChainDigest && localDigest.toLowerCase() !== onChainDigest.toLowerCase());

  // Binding assertions: assert everything props/sdk actually provide;
  // anything not provided is "unverified", never silently "verified".
  const bindingChecks: BindingCheck[] = [
    {
      key: "chain",
      status: Number(context.chainId) === EXPECTED_CHAIN_ID ? "verified" : "mismatch",
      expected: String(EXPECTED_CHAIN_ID),
      actual: String(context.chainId ?? "-"),
    },
    {
      key: "factory",
      // 17C: on-chain launcher.vaultFactory() wins over the host string.
      status: snapshot?.launcherFactory
        ? sameAddress(snapshot.launcherFactory, EXPECTED_FACTORY_ADDRESS) ? "verified" : "mismatch"
        : !context.factoryAddress ? "unverified" : sameAddress(context.factoryAddress, EXPECTED_FACTORY_ADDRESS) ? "unverified" : "mismatch",
      expected: EXPECTED_FACTORY_ADDRESS,
      actual: snapshot?.launcherFactory || context.factoryAddress || "-",
    },
    {
      key: "token",
      // On-chain launcher.token() (read only via the pinned launcher)
      // wins over the host string, same as factory above.
      status: snapshot?.launcherToken
        ? EXPECTED_PROOF_TOKEN_ADDRESSES.some((a) => sameAddress(a, snapshot.launcherToken)) ? "verified" : "mismatch"
        : !context.tokenAddress ? "unverified" : EXPECTED_PROOF_TOKEN_ADDRESSES.some((a) => sameAddress(a, context.tokenAddress)) ? "unverified" : "mismatch",
      expected: EXPECTED_PROOF_TOKEN_ADDRESSES.join(", "),
      actual: snapshot?.launcherToken || context.tokenAddress || "-",
    },
    {
      key: "vaultTaxToken",
      status: !snapshot?.taxToken || !context.tokenAddress ? "unverified" : sameAddress(snapshot.taxToken, context.tokenAddress) ? "verified" : "mismatch",
      expected: context.tokenAddress || "-",
      actual: snapshot?.taxToken || "-",
    },
    {
      key: "launcher",
      status: !snapshot?.launcher ? "unverified" : sameAddress(snapshot.launcher, EXPECTED_LAUNCHER_ADDRESS) ? "verified" : "mismatch",
      expected: EXPECTED_LAUNCHER_ADDRESS,
      actual: snapshot?.launcher || "-",
    },
    {
      key: "vault",
      // 17C: pinned deployment vault; a clone vault is a mismatch and
      // disables claim/sync via bindingMismatch.
      status: sameAddress(context.vaultAddress, EXPECTED_VAULT_ADDRESS) ? "verified" : "mismatch",
      expected: EXPECTED_VAULT_ADDRESS,
      actual: context.vaultAddress || "-",
    },
  ];
  const bindingMismatch = bindingChecks.some((check) => check.status === "mismatch");
  const bindingUnverified = bindingChecks.some((check) => check.status === "unverified");

  const buttonState = (action: ActionKey) => (activeAction === action ? txState : "idle");

  const runAction = useCallback(
    async (action: ActionKey, task: () => Promise<void>) => {
      setError(null);
      setActiveAction(action);
      try {
        await task();
        setTxState("success");
        // Refresh is best-effort: if it throws, the tx still landed.
        // Reporting "failed" here invites a retry claim that reverts
        // (ephemeral reused) and burns gas (BUG-HUNT-12B).
        await loadData().catch(() => undefined);
      } catch (nextError) {
        setTxState("failed");
        setError(
          handleTxError(nextError, {
            wrongNetwork: t("errors.switchNetwork", undefined, { requiredChain: sdk.wallet.requiredChainLabel }),
            reverted: t("errors.txFailed"),
            unknown: t("errors.txFailed"),
          }),
        );
      } finally {
        if (resetTimerRef.current !== null) window.clearTimeout(resetTimerRef.current);
        resetTimerRef.current = window.setTimeout(() => {
          resetTimerRef.current = null;
          setActiveAction(null);
          setTxState("idle");
        }, 300);
      }
    },
    [loadData, sdk.wallet.requiredChainLabel, t],
  );

  async function handleClaim() {
    if (bindingMismatch || digestMismatch) {
      setError(t("errors.bindingMismatch"));
      return;
    }
    if (!isActionAvailableForPhase("claim", claimPhase)) {
      setError(t("errors.phaseUnavailable"));
      return;
    }
    if (!previewConfirmed) {
      setError(t("errors.previewNotConfirmed"));
      return;
    }
    if (!context.userAddress) {
      setError(t("errors.connectWallet"));
      return;
    }
    if (wrongNetwork) {
      setError(t("errors.switchNetwork", undefined, { requiredChain: sdk.wallet.requiredChainLabel }));
      return;
    }
    let epochId: bigint;
    try {
      epochId = BigInt(epochIdInput.trim());
      if (epochId <= 0n) throw new Error("epoch");
    } catch {
      setError(t("errors.invalidEpoch"));
      return;
    }
    if (!isValidAddress(ephemeral.trim()) || ephemeral.trim() === ZERO_ADDRESS) {
      setError(t("errors.invalidEphemeral"));
      return;
    }
    if (!isValidAddress(stealth.trim()) || stealth.trim() === ZERO_ADDRESS) {
      setError(t("errors.invalidStealth"));
      return;
    }
    // Freshness guard the contract cannot do: it does not know the holder's
    // wallet, this UI does. Stealth/ephemeral equal to the connected wallet
    // (or a known role/vault/token address) links the claim with certainty.
    const linked = [context.userAddress, snapshot?.operator, snapshot?.guardian, snapshot?.launcher, context.vaultAddress, context.tokenAddress, context.factoryAddress, snapshot?.quoteToken, EXPECTED_VAULT_ADDRESS, EXPECTED_LAUNCHER_ADDRESS, EXPECTED_FACTORY_ADDRESS]
      .filter(Boolean)
      .map((a) => String(a).toLowerCase());
    if (linked.includes(ephemeral.trim().toLowerCase()) || ephemeral.trim().toLowerCase() === stealth.trim().toLowerCase()) {
      setError(t("errors.invalidEphemeral"));
      return;
    }
    if (linked.includes(stealth.trim().toLowerCase())) {
      setError(t("errors.invalidStealth"));
      return;
    }
    const proof = proofInput
      .split(/[\s,]+/)
      .map((part) => part.trim())
      .filter(Boolean);
    const expectedDepth = claimEpoch && claimEpoch.id === epochId
      ? (claimEpoch.info.leafCount > 1n ? (claimEpoch.info.leafCount - 1n).toString(2).length : 0)
      : null;
    if (proof.length === 0 || (expectedDepth !== null && proof.length !== expectedDepth) || proof.some((part) => !/^0x[0-9a-fA-F]{64}$/.test(part))) {
      setError(t("errors.invalidProof"));
      return;
    }
    if (!/^0x[0-9a-fA-F]{130}$/.test(signature.trim())) {
      setError(t("errors.invalidSignature"));
      return;
    }
    await runAction("claim", async () => {
      setTxState("simulating");
      const simulation = await sdk.simulateContract({
        contract: "vault",
        address: context.vaultAddress,
        abi: vaultAbi,
        functionName: "claim",
        args: [epochId, ephemeral.trim() as Address, stealth.trim() as Address, proof as `0x${string}`[], signature.trim() as `0x${string}`],
      });
      setTxState("writing");
      const hash = await sdk.writeContract(simulation.request);
      setTxState("confirming");
      await sdk.waitForTx(hash);
      sdk.notify.success(t("messages.claimSuccess"));
      setProofInput("");
      setSignature("");
    });
  }

  async function handleSync() {
    if (bindingMismatch) {
      setError(t("errors.bindingMismatch"));
      return;
    }
    if (!context.userAddress) {
      setError(t("errors.connectWallet"));
      return;
    }
    if (wrongNetwork) {
      setError(t("errors.switchNetwork", undefined, { requiredChain: sdk.wallet.requiredChainLabel }));
      return;
    }
    await runAction("sync", async () => {
      setTxState("simulating");
      const simulation = await sdk.simulateContract({
        contract: "vault",
        address: context.vaultAddress,
        abi: vaultAbi,
        functionName: "sync",
      });
      setTxState("writing");
      const hash = await sdk.writeContract(simulation.request);
      setTxState("confirming");
      await sdk.waitForTx(hash);
      sdk.notify.success(t("messages.syncSuccess"));
    });
  }

  async function handleSwitchNetwork() {
    setError(null);
    try {
      await sdk.wallet.switchChain();
    } catch (nextError) {
      setError(
        handleTxError(nextError, {
          wrongNetwork: t("errors.switchNetwork", undefined, { requiredChain: sdk.wallet.requiredChainLabel }),
        }),
      );
    }
  }

  const quoteSymbol = sanitizeDisplaySymbol(snapshot?.quoteSymbol);
  const quoteDecimals = snapshot?.quoteDecimals ?? 18;

  return (
    <div className="w-full min-w-0 overflow-hidden space-y-3 bg-[linear-gradient(rgba(255,255,255,0.018)_1px,transparent_1px),linear-gradient(90deg,rgba(255,255,255,0.018)_1px,transparent_1px)] bg-[length:34px_34px] sm:space-y-4">
      <Card className="min-w-0 overflow-hidden break-words [overflow-wrap:anywhere] rounded-[18px] border-white/10 bg-gradient-to-b from-[#0e141d] to-[#070b11] shadow-[0_20px_70px_-38px_rgba(76,141,255,0.65)]">
        <CardHeader className="p-4 pb-3 sm:p-5 sm:pb-4">
          <div className="flex min-w-0 flex-wrap items-start justify-between gap-3">
            <div className="min-w-0 space-y-2">
              <div className="flex min-w-0 items-center gap-2">
                <span className="h-2.5 w-2.5 rounded-full bg-[#4c8dff] shadow-[0_0_12px_rgba(76,141,255,0.85)]" />
                <CardTitle className="text-base sm:text-lg">{t("title")}</CardTitle>
              </div>
              <p className="max-w-2xl text-sm font-medium leading-6 text-[#7c8899]">{t("subtitle")}</p>
            </div>
            <div className="flex min-w-0 flex-wrap justify-end gap-2">
              <StatusBadge tone="success">{t("badges.live")}</StatusBadge>
              <StatusBadge tone={riskTone}>{riskLabel}</StatusBadge>
              <StatusBadge tone="neutral">{marketPhaseLabel}</StatusBadge>
            </div>
          </div>
        </CardHeader>
        <CardContent className="space-y-3 p-4 pt-0 sm:space-y-4 sm:p-5 sm:pt-0">
          <div className="grid min-w-0 [&>*]:min-w-0 gap-3 lg:grid-cols-[1.15fr_0.85fr] lg:gap-4">
            <div className="rounded-[14px] border border-white/10 bg-black/25 p-3 sm:rounded-[16px] sm:p-4">
              <div className="flex min-w-0 flex-wrap items-center gap-2">
                <span className="text-sm font-semibold text-[#eaf1f8]">{t("sections.mechanism")}</span>
              </div>
              <div className="mt-3 flex items-stretch gap-1.5 sm:mt-4 sm:gap-2">
                <div className="min-w-0 flex-1 rounded-[10px] border border-white/10 bg-white/[0.03] px-2 py-2 text-center sm:rounded-[11px] sm:py-3">
                  <div className="truncate text-xs font-semibold text-[#eaf1f8] sm:text-sm">{t("flow.revenue")}</div>
                  <div className="mt-0.5 truncate text-[10px] font-medium text-[#5a6678] sm:mt-1">{t("flow.revenueDetail")}</div>
                </div>
                <div className="grid min-w-0 [&>*]:min-w-0 place-items-center font-mono text-sm font-semibold text-[#4c8dff]">
                  <ArrowRight className="h-4 w-4" />
                </div>
                <div className="min-w-0 flex-1 rounded-[10px] border border-white/10 bg-white/[0.03] px-2 py-2 text-center sm:rounded-[11px] sm:py-3">
                  <div className="truncate text-xs font-semibold text-[#eaf1f8] sm:text-sm">{t("flow.epoch")}</div>
                  <div className="mt-0.5 truncate text-[10px] font-medium text-[#5a6678] sm:mt-1">{t("flow.epochDetail")}</div>
                </div>
                <div className="grid min-w-0 [&>*]:min-w-0 place-items-center font-mono text-sm font-semibold text-[#4c8dff]">
                  <ArrowRight className="h-4 w-4" />
                </div>
                <div className="min-w-0 flex-1 rounded-[10px] border border-white/10 bg-white/[0.03] px-2 py-2 text-center sm:rounded-[11px] sm:py-3">
                  <div className="truncate text-xs font-semibold text-[#eaf1f8] sm:text-sm">{t("flow.claim")}</div>
                  <div className="mt-0.5 truncate text-[10px] font-medium text-[#5a6678] sm:mt-1">{t("flow.claimDetail")}</div>
                </div>
              </div>
              <p className="mt-3 text-xs font-semibold leading-5 text-[#7c8899] sm:mt-4 sm:text-sm sm:leading-6">{t("flow.description")}</p>
              <div className="mt-3 rounded-[12px] border border-[#4c8dff]/30 bg-[#4c8dff]/10 px-3 py-2 text-sm font-medium leading-5 text-[#c8dcff] sm:mt-4">
                {t("notices.privacy")}
              </div>
            </div>

            <div className="grid min-w-0 [&>*]:min-w-0 grid-cols-2 gap-2 lg:grid-cols-1 lg:gap-3">
              <Metric
                label={t("labels.denomination")}
                value={epoch ? `${formatTokenAmount(epoch.denomination, quoteDecimals, 4)} ${quoteSymbol}` : "-"}
                hint={`${t("labels.epochId")} ${snapshot?.epochCount ? snapshot.epochCount.toString() : "-"}`}
                tone="primary"
              />
              <Metric
                label={t("labels.claimed")}
                value={epoch ? `${epoch.claimedCount.toString()} / ${epoch.leafCount.toString()}` : "-"}
                hint={epochStatus}
                tone={phaseOf(epoch, nowSeconds) === "open" ? "success" : "warning"}
              />
              <Metric
                label={t("labels.unallocated")}
                value={snapshot ? `${formatTokenAmount(snapshot.unallocated, quoteDecimals, 3)} ${quoteSymbol}` : "-"}
                hint={`${t("labels.totalClaimed")}: ${snapshot ? formatTokenAmount(snapshot.totalClaimed, quoteDecimals, 3) : "-"}`}
              />
            </div>
          </div>

          {riskLevel === null ? <Alert tone="danger">{t("notices.riskMissing")}</Alert> : null}
          {bindingMismatch ? (
            <Alert tone="danger">{t("binding.mismatchWarning")}</Alert>
          ) : bindingUnverified ? (
            <div role="status" className="rounded-[12px] border border-amber-400/40 bg-amber-400/10 px-3 py-2 text-sm font-medium leading-5 text-amber-200">
              {t("binding.unverifiedNote")}
            </div>
          ) : null}
          <div className="rounded-[14px] border border-white/10 bg-black/25 p-3 sm:p-4">
            <div className="text-sm font-semibold text-[#eaf1f8]">{t("binding.title")}</div>
            <div className="mt-2 space-y-1.5">
              {bindingChecks.map((check) => (
                <div key={check.key} className="flex min-w-0 flex-wrap items-baseline gap-x-2 text-xs leading-5">
                  <span className={check.status === "mismatch" ? "font-bold text-red-400" : check.status === "verified" ? "font-semibold text-emerald-300" : "font-semibold text-amber-300"}>
                    {check.status === "verified" ? t("binding.verified") : check.status === "mismatch" ? t("binding.mismatch") : t("binding.unverified")}
                  </span>
                  <span className="font-medium text-[#7c8899]">{check.key === "chain" ? t("binding.chain") : check.key === "factory" ? t("binding.factory") : check.key === "token" ? t("binding.token") : check.key === "vaultTaxToken" ? t("binding.vaultTaxToken") : check.key === "launcher" ? t("binding.launcher") : t("binding.vault")}</span>
                  <span className="min-w-0 break-all font-mono text-[#c8dcff]">{check.actual}</span>
                  {check.expected !== "-" ? <span className="min-w-0 break-all font-mono text-[#5a6678]">({t("binding.expected")}: {check.expected})</span> : null}
                </div>
              ))}
            </div>
            <p className="mt-2 text-xs font-medium leading-5 text-[#7c8899]">{t("binding.proofTokenNote")}</p>
          </div>
          {loadFailed ? <Alert tone="danger">{t("errors.loadFailed")}</Alert> : null}
          {error ? <Alert tone="danger">{error}</Alert> : null}

          <div className="grid min-w-0 [&>*]:min-w-0 grid-cols-2 overflow-hidden rounded-[14px] border border-white/10 sm:rounded-[16px] lg:grid-cols-4">
            <div className="min-w-0 border-white/10 bg-[#0e141d] p-3 lg:border-r">
              <div className="truncate text-xs font-medium text-[#7c8899]">{t("labels.vault")}</div>
              <div className="mt-2 min-w-0 text-sm font-semibold leading-tight text-[#eaf1f8]">
                <AddressLink address={context.vaultAddress} explorerBaseUrl={context.explorerBaseUrl} />
              </div>
            </div>
            <div className="min-w-0 border-l border-white/10 bg-[#0e141d] p-3 lg:border-r">
              <div className="truncate text-xs font-medium text-[#7c8899]">{t("labels.token")}</div>
              <div className="mt-2 min-w-0 text-sm font-semibold leading-tight text-[#eaf1f8]">
                <AddressLink address={context.tokenAddress} explorerBaseUrl={context.explorerBaseUrl} label={context.tokenSymbol ? sanitizeDisplaySymbol(context.tokenSymbol, "token") : context.tokenSymbol} />
              </div>
            </div>
            <div className="min-w-0 border-t border-white/10 bg-[#0e141d] p-3 sm:border-l lg:border-l-0 lg:border-t-0 lg:border-r">
              <div className="truncate text-xs font-medium text-[#7c8899]">{t("labels.factory")}</div>
              <div className="mt-2 min-w-0 break-all font-mono text-sm font-semibold leading-tight text-[#eaf1f8]">{context.factoryAddress || "-"}</div>
            </div>
            <div className="min-w-0 border-l border-t border-white/10 bg-[#0e141d] p-3 lg:border-t-0">
              <div className="truncate text-xs font-medium text-[#7c8899]">{t("labels.user")}</div>
              <div className="mt-2 min-w-0 break-all font-mono text-sm font-semibold leading-tight text-[#eaf1f8]">{context.userAddress ?? "-"}</div>
            </div>
          </div>

          <div className="grid min-w-0 [&>*]:min-w-0 gap-3 sm:grid-cols-2 lg:grid-cols-4">
            <DetailTile icon={<Activity className="h-4 w-4" />} label={t("labels.epochStatus")} value={epochStatus} detail={`${t("labels.chain")} ${context.chainId}`} tone={claimsOpen ? "success" : "muted"} />
            <DetailTile label={t("labels.claimStart")} value={formatDateTime(epoch?.claimStart)} detail={t("labels.deadline") + ": " + formatDateTime(epoch?.deadline)} tone="muted" />
            <DetailTile
              label={t("labels.operator")}
              value={snapshot ? <AddressLink address={snapshot.operator} explorerBaseUrl={context.explorerBaseUrl} /> : "-"}
              detail={snapshot ? `${t("labels.guardian")}: ${snapshot.guardian}` : undefined}
              tone="muted"
            />
            <DetailTile
              icon={<Wallet className="h-4 w-4" />}
              label={t("labels.walletState")}
              value={context.userAddress ? t("states.walletConnected") : t("states.walletRequired")}
              detail={t("hints.walletState")}
              tone={context.userAddress ? "success" : "warning"}
            />
          </div>

          <div className="rounded-[14px] border border-white/10 bg-black/30 p-3 sm:rounded-[16px] sm:p-4">
            <div className="flex min-w-0 items-center gap-2 text-sm font-semibold text-[#eaf1f8]">
              <ShieldCheck className="h-4 w-4 text-[#4c8dff]" />
              {t("sections.claim")}
            </div>
            <p className="mt-1 text-xs font-medium leading-5 text-[#7c8899]">{t("claim.hint")}</p>
            <div className="mt-3 grid min-w-0 [&>*]:min-w-0 gap-3 sm:grid-cols-2">
              <label className="min-w-0 space-y-1">
                <span className="text-xs font-medium text-[#7c8899]">{t("claim.epochId")}</span>
                <Input value={epochIdInput} onChange={(event) => { setEpochIdInput(event.target.value.slice(0, 78)); setSignature(""); setPreviewConfirmed(false); }} inputMode="numeric" className="min-w-0" />
              </label>
              <label className="min-w-0 space-y-1">
                <span className="text-xs font-medium text-[#7c8899]">{t("claim.ephemeral")}</span>
                <Input value={ephemeral} onChange={(event) => { setEphemeral(event.target.value.slice(0, 66)); setSignature(""); setPreviewConfirmed(false); }} placeholder={t("claim.ephemeralPlaceholder")} className="min-w-0 break-all" />
              </label>
              <label className="min-w-0 space-y-1">
                <span className="text-xs font-medium text-[#7c8899]">{t("claim.stealth")}</span>
                <Input value={stealth} onChange={(event) => { setStealth(event.target.value.slice(0, 66)); setSignature(""); setPreviewConfirmed(false); }} placeholder={t("claim.stealthPlaceholder")} className="min-w-0 break-all" />
              </label>
              <label className="min-w-0 space-y-1">
                <span className="text-xs font-medium text-[#7c8899]">{t("claim.proof")}</span>
                <Input value={proofInput} onChange={(event) => { setProofInput(event.target.value.slice(0, 4096)); setPreviewConfirmed(false); }} placeholder={t("claim.proofPlaceholder")} className="min-w-0 break-all" />
              </label>
              <div className="min-w-0 space-y-2 rounded-[12px] border border-amber-400/40 bg-amber-400/[0.07] p-3 sm:col-span-2">
                <div className="text-sm font-semibold text-amber-200">{t("preview.title")}</div>
                <dl className="space-y-1 text-xs leading-5">
                  {[
                    [t("preview.vault"), context.vaultAddress || "-"],
                    [t("preview.chainId"), `${EXPECTED_CHAIN_ID} (${t("binding.expected")}) / ${context.chainId ?? "-"}`],
                    [t("preview.epochId"), selectedEpochId !== null ? selectedEpochId.toString() : "-"],
                    [t("preview.stealth"), stealthValid ? stealth.trim() : "-"],
                    [t("preview.ephemeral"), ephemeralValid ? ephemeral.trim() : "-"],
                    [t("labels.denomination"), snapshot && claimEpoch && selectedEpochId !== null && claimEpoch.id === selectedEpochId ? `${formatTokenAmount(claimEpoch.info.denomination, quoteDecimals, 6)} ${quoteSymbol}` : "-"],
                    [t("labels.deadline"), claimEpoch && selectedEpochId !== null && claimEpoch.id === selectedEpochId ? formatDateTime(claimEpoch.info.deadline) : "-"],
                    [t("preview.digest"), localDigest ?? t("preview.digestPending")],
                  ].map(([label, value]) => (
                    <div key={label} className="flex min-w-0 flex-wrap gap-x-2">
                      <dt className="font-medium text-[#7c8899]">{label}</dt>
                      <dd className="min-w-0 break-all font-mono text-[#eaf1f8]">{value}</dd>
                    </div>
                  ))}
                </dl>
                {digestMismatch ? <p role="alert" className="text-xs font-bold leading-5 text-red-400">{t("errors.digestMismatch")}</p> : null}
                <p className="text-xs font-semibold leading-5 text-red-300">{t("preview.noPrivateKey")}</p>
                <p className="text-xs font-medium leading-5 text-amber-100/90">{t("preview.rawHashWarning")}</p>
                <p className="text-xs font-medium leading-5 text-[#7c8899]">{t("preview.eip712Required")}</p>
                <label className="flex min-w-0 items-start gap-2 text-xs font-semibold leading-5 text-[#eaf1f8]">
                  <input
                    type="checkbox"
                    checked={previewConfirmed}
                    disabled={!localDigest || bindingMismatch || digestMismatch}
                    onChange={(event) => setPreviewConfirmed(event.target.checked)}
                    className="mt-0.5 h-4 w-4 shrink-0"
                  />
                  <span>{t("preview.confirmLabel")}</span>
                </label>
              </div>
              <label className="min-w-0 space-y-1 sm:col-span-2">
                <span className="text-xs font-medium text-[#7c8899]">{t("claim.signature")}</span>
                <Input value={signature} onChange={(event) => setSignature(event.target.value.slice(0, 200))} placeholder={t("claim.signaturePlaceholder")} disabled={!previewConfirmed} className="min-w-0 break-all" />
              </label>
            </div>
            <div className="mt-3 flex min-w-0 flex-wrap gap-2">
              <TxButton idleLabel={t("buttons.claim")} state={buttonState("claim")} onClick={() => void handleClaim()} disabled={!context.userAddress || wrongNetwork || bindingMismatch || digestMismatch || !previewConfirmed || !isActionAvailableForPhase("claim", claimPhase) || activeAction !== null} />
              <TxButton idleLabel={t("buttons.sync")} state={buttonState("sync")} onClick={() => void handleSync()} disabled={!context.userAddress || wrongNetwork || bindingMismatch || !isActionAvailableForPhase("sync", claimPhase) || activeAction !== null} />
              {wrongNetwork ? (
                <Button type="button" variant="secondary" onClick={() => void handleSwitchNetwork()}>
                  {t("buttons.switchNetwork")}
                </Button>
              ) : null}
            </div>
            {!isActionAvailableForPhase("claim", claimPhase) ? (
              <p role="status" className="mt-2 text-xs font-medium leading-5 text-amber-200">
                {t("phase.unavailableHint")} {claimPhase === "none" ? t("phase.none") : claimPhase === "challenge" ? t("phase.challenge") : claimPhase === "open" ? t("phase.open") : claimPhase === "closed" ? t("phase.closed") : claimPhase === "ended" ? t("phase.ended") : t("phase.exhausted")}
              </p>
            ) : null}
          </div>
        </CardContent>
      </Card>
    </div>
  );
}
