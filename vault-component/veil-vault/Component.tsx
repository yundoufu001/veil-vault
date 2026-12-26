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
import { vaultAbi } from "./VaultABI";

type EpochTuple = readonly [string, string, bigint, bigint, bigint, bigint, bigint, boolean];
type ActionKey = "claim" | "sync";

interface VaultSnapshot {
  quoteToken: Address;
  quoteSymbol: string;
  quoteDecimals: number;
  operator: Address;
  guardian: Address;
  epochCount: bigint;
  unallocated: bigint;
  totalClaimed: bigint;
  epoch?: {
    denomination: bigint;
    leafCount: bigint;
    claimedCount: bigint;
    claimStart: bigint;
    deadline: bigint;
    closed: boolean;
  };
}

function formatDateTime(timestamp?: bigint) {
  if (!timestamp || timestamp <= 0n) return "-";
  return new Date(parseInt(timestamp.toString(), 10) * 1000).toLocaleString();
}

export default function VeilVault(_props: VaultComponentProps) {
  const sdk = useFlapSdk();
  const { context, i18n } = sdk;
  const t = i18n.t;
  const host = readTaxVaultHostContext(context.host);
  const [snapshot, setSnapshot] = useState<VaultSnapshot | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [activeAction, setActiveAction] = useState<ActionKey | null>(null);
  const [txState, setTxState] = useState<TxButtonState>("idle");
  const [epochIdInput, setEpochIdInput] = useState("");
  const [ephemeral, setEphemeral] = useState("");
  const [stealth, setStealth] = useState("");
  const [proofInput, setProofInput] = useState("");
  const [signature, setSignature] = useState("");
  const [now, setNow] = useState(() => Date.now());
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
  const nowSeconds = Math.floor(now / 1000);
  const epoch = snapshot?.epoch;
  const epochStatus = !snapshot
    ? t("states.loading")
    : !epoch
      ? t("states.noEpoch")
      : epoch.closed
        ? t("states.closed")
        : epoch.claimedCount >= epoch.leafCount
          ? t("states.exhausted")
          : BigInt(nowSeconds) < epoch.claimStart
            ? t("states.challenge")
            : BigInt(nowSeconds) > epoch.deadline
              ? t("states.ended")
              : t("states.claimsOpen");
  const claimsOpen = Boolean(epoch) && !epoch?.closed && BigInt(nowSeconds) >= (epoch?.claimStart ?? 0n) && BigInt(nowSeconds) <= (epoch?.deadline ?? 0n);

  const loadData = useCallback(async () => {
    const seq = ++loadSeqRef.current;
    const [quoteToken, operator, guardian, epochCount, unallocated, totalClaimed] = await Promise.all([
      sdk.readContract<Address>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "quoteToken" }),
      sdk.readContract<Address>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "operator" }),
      sdk.readContract<Address>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "guardian" }),
      sdk.readContract<bigint>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "epochCount" }),
      sdk.readContract<bigint>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "unallocated" }),
      sdk.readContract<bigint>({ contract: "vault", address: context.vaultAddress, abi: vaultAbi, functionName: "totalClaimed" }),
    ]);
    const [quoteSymbol, quoteDecimals] =
      quoteToken !== ZERO_ADDRESS
        ? await Promise.all([
            sdk.readContract<string>({ contract: "token", address: quoteToken, abi: erc20Abi, functionName: "symbol" }).catch(() => "quote"),
            sdk.readContract<number>({ contract: "token", address: quoteToken, abi: erc20Abi, functionName: "decimals" }).catch(() => 18),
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
    if (seq !== loadSeqRef.current) return;
    setSnapshot({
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
    void loadData().catch(() => undefined); // preview host may not resolve the vault yet; metrics stay in loading state
    const timer = setInterval(() => {
      void loadData().catch(() => undefined);
    }, 15000);
    return () => clearInterval(timer);
  }, [loadData, sdk.refetchNonce]);

  useEffect(() => {
    return () => {
      if (resetTimerRef.current !== null) window.clearTimeout(resetTimerRef.current);
    };
  }, []);

  const buttonState = (action: ActionKey) => (activeAction === action ? txState : "idle");

  const runAction = useCallback(
    async (action: ActionKey, task: () => Promise<void>) => {
      setError(null);
      setActiveAction(action);
      try {
        await task();
        setTxState("success");
        await loadData();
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
    const linked = [context.userAddress, snapshot?.operator, snapshot?.guardian, context.vaultAddress, context.tokenAddress]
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
    if (proof.length === 0 || proof.some((part) => !/^0x[0-9a-fA-F]{64}$/.test(part))) {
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

  const quoteSymbol = snapshot?.quoteSymbol ?? "quote";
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
                tone={claimsOpen ? "success" : "warning"}
              />
              <Metric
                label={t("labels.unallocated")}
                value={snapshot ? `${formatTokenAmount(snapshot.unallocated, quoteDecimals, 3)} ${quoteSymbol}` : "-"}
                hint={`${t("labels.totalClaimed")}: ${snapshot ? formatTokenAmount(snapshot.totalClaimed, quoteDecimals, 3) : "-"}`}
              />
            </div>
          </div>

          {riskLevel === null ? <Alert tone="danger">{t("notices.riskMissing")}</Alert> : null}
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
                <AddressLink address={context.tokenAddress} explorerBaseUrl={context.explorerBaseUrl} label={context.tokenSymbol} />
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
                <Input value={epochIdInput} onChange={(event) => { setEpochIdInput(event.target.value); setSignature(""); }} inputMode="numeric" className="min-w-0" />
              </label>
              <label className="min-w-0 space-y-1">
                <span className="text-xs font-medium text-[#7c8899]">{t("claim.ephemeral")}</span>
                <Input value={ephemeral} onChange={(event) => { setEphemeral(event.target.value); setSignature(""); }} placeholder={t("claim.ephemeralPlaceholder")} className="min-w-0 break-all" />
              </label>
              <label className="min-w-0 space-y-1">
                <span className="text-xs font-medium text-[#7c8899]">{t("claim.stealth")}</span>
                <Input value={stealth} onChange={(event) => { setStealth(event.target.value); setSignature(""); }} placeholder={t("claim.stealthPlaceholder")} className="min-w-0 break-all" />
              </label>
              <label className="min-w-0 space-y-1">
                <span className="text-xs font-medium text-[#7c8899]">{t("claim.proof")}</span>
                <Input value={proofInput} onChange={(event) => setProofInput(event.target.value)} placeholder={t("claim.proofPlaceholder")} className="min-w-0 break-all" />
              </label>
              <label className="min-w-0 space-y-1 sm:col-span-2">
                <span className="text-xs font-medium text-[#7c8899]">{t("claim.signature")}</span>
                <Input value={signature} onChange={(event) => setSignature(event.target.value)} placeholder={t("claim.signaturePlaceholder")} className="min-w-0 break-all" />
              </label>
            </div>
            <div className="mt-3 flex min-w-0 flex-wrap gap-2">
              <TxButton idleLabel={t("buttons.claim")} state={buttonState("claim")} onClick={() => void handleClaim()} disabled={!context.userAddress || wrongNetwork || !claimsOpen || activeAction !== null} />
              <TxButton idleLabel={t("buttons.sync")} state={buttonState("sync")} onClick={() => void handleSync()} disabled={!context.userAddress || wrongNetwork || activeAction !== null} />
              {wrongNetwork ? (
                <Button type="button" variant="secondary" onClick={() => void handleSwitchNetwork()}>
                  {t("buttons.switchNetwork")}
                </Button>
              ) : null}
            </div>
          </div>
        </CardContent>
      </Card>
    </div>
  );
}
