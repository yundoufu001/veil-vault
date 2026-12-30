// VeilLauncher detail component (Flap Pool Launch, launcher-detail/v1).
// Read-only: shows raise progress and launch state from the manifest reads.
// Contribution / refund / contributor-claim writes stay in the Mini App /
// contract surface; this package declares no transactions.
//
// Binding assertions (BUG-HUNT-10 High / clone-launcher defence): these
// constants mirror manifest.json for this artifact and MUST be updated
// together with it on every redeploy. Props provide identity.chainId
// only — no factoryAddress and no manifest launcher address — so chain is
// asserted, while factory/launcher are shown as UNVERIFIED, never faked
// as verified. A chain mismatch renders a red warning; this component is
// read-only, so there is no claim/contribute button here to disable.
const EXPECTED_CHAIN_ID = 97;
const EXPECTED_FACTORY_ADDRESS = "0x4f9a1a3835363444f19338E8C8AFe531Ec7715C1";

type LauncherProps = {
  context: Readonly<{
    identity: { chainId: number };
    launcherAddress: string | null;
    snapshot: Readonly<{
      raised?: string | null;
      targetRaise?: string | null;
      saleDeadline?: string | null;
      launched?: boolean | null;
      cancelled?: boolean | null;
      token?: string | null;
      boughtTokens?: string | null;
      chainNow?: string | null;
    }> | null;
  }>;
  messages: Record<string, string>;
  host: Readonly<{ redirect?(path: string): boolean }>;
};

export function Launcher({ context, messages }: LauncherProps) {
  const { launcherAddress, snapshot } = context;
  const chainId = context.identity?.chainId;
  const chainMismatch = chainId !== EXPECTED_CHAIN_ID;
  // A snapshot whose launched/cancelled reads are missing is unknown,
  // not "raising"; a passed saleDeadline without launch means refunds
  // are open (contract refund gate), not a live raise.
  // VERIFY low (v18): expiry judged by on-chain chainNow(), never the
  // viewer's clock; missing chainNow means expiry is unknown, not local.
  const deadline = snapshot?.saleDeadline != null && /^[0-9]+$/.test(String(snapshot.saleDeadline).trim())
    ? BigInt(String(snapshot.saleDeadline).trim()) : null;
  const chainNow = snapshot?.chainNow != null && /^[0-9]+$/.test(String(snapshot.chainNow).trim())
    ? BigInt(String(snapshot.chainNow).trim()) : null;
  const expired = snapshot?.launched === false && snapshot?.cancelled === false
    && deadline !== null && deadline > 0n && chainNow !== null && chainNow >= deadline;
  const status = snapshot?.launched === true ? messages.launched
    : snapshot?.cancelled === true ? messages.cancelled
    : expired ? (messages.expired ?? "Sale ended (deadline passed, not launched — refunds open)")
    : snapshot?.launched === false && snapshot?.cancelled === false ? messages.raising
    : messages.unknown;
  const raisedPct = (() => {
    try {
      const r = BigInt(String(snapshot?.raised ?? "").trim());
      const t = BigInt(String(snapshot?.targetRaise ?? "").trim());
      return t > 0n && r >= 0n ? ` (${(Number((r * 1000n) / t) / 10).toFixed(1)}% of target)` : "";
    } catch { return ""; }
  })();
  const deadlineLabel = snapshot?.saleDeadline == null ? messages.unknown
    : deadline !== null && deadline > 0n
      ? `${snapshot.saleDeadline} (unix seconds)`
      : String(snapshot.saleDeadline);
  const rows: Array<[string, string]> = [
    [messages.status, status],
    [messages.chainId ?? "Chain id", `${chainId ?? "-"} (${messages.expectedChain ?? "expected"} ${EXPECTED_CHAIN_ID})`],
    // Factory cannot be asserted from props: display the manifest value
    // explicitly labelled unverified instead of pretending a check ran.
    [messages.factoryAddress ?? "Factory (manifest, unverified)", `${EXPECTED_FACTORY_ADDRESS} — UNVERIFIED`],
    [messages.raised, snapshot?.raised != null ? `${snapshot.raised}${raisedPct}` : messages.unknown],
    [messages.targetRaise, snapshot?.targetRaise ?? messages.unknown],
    [messages.saleDeadline, deadlineLabel],
  ];
  if (snapshot?.boughtTokens != null) rows.push([messages.boughtTokens ?? "Tokens bought for contributors (raw units)", snapshot.boughtTokens]);
  if (snapshot?.token) rows.push([messages.token, snapshot.token]);

  return (
    <section style={{ padding: 20, border: "1px solid #484B51", borderRadius: 8, overflowWrap: "anywhere" }}>
      <h2 style={{ margin: 0 }}>{messages.title}</h2>
      <p>{messages.intro}</p>
      {chainMismatch ? (
        <p role="alert" style={{ color: "#ff4d4f", fontWeight: 700 }}>
          {messages.bindingMismatch ??
            "BINDING MISMATCH: chain id does not match this component's manifest binding. This may be a clone lookalike launcher — do not contribute or send funds based on this page."}
        </p>
      ) : (
        <p role="status">{messages.bindingVerified ?? "Chain binding verified."}</p>
      )}
      <p role="status" style={{ color: "#e8a13a" }}>
        {messages.bindingUnverified ??
          "Factory and launcher addresses cannot be verified from host props and are UNVERIFIED, not verified. Any manifest token entry is only a package proof input, not a production binding guarantee."}
      </p>
      {launcherAddress ? (
        <dl style={{ display: "grid", gap: 8, margin: "16px 0" }}>
          <dt>{messages.launcherAddress}</dt>
          <dd style={{ margin: 0 }}><code>{launcherAddress}</code></dd>
          {rows.map(([label, value]) => (
            <div key={label} style={{ display: "contents" }}>
              <dt>{label}</dt>
              <dd style={{ margin: 0 }}><code>{value}</code></dd>
            </div>
          ))}
        </dl>
      ) : <p role="status">{messages.noInstance}</p>}
      <p>{messages.privacyNote}</p>
    </section>
  );
}
