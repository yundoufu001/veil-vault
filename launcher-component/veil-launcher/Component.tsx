// VeilLauncher detail component (Flap Pool Launch, launcher-detail/v1).
// Read-only: shows raise progress and launch state from the manifest reads.
// Contribution / refund / contributor-claim writes stay in the Mini App /
// contract surface; this package declares no transactions.
//
// Binding assertions (BUG-HUNT-10 High / clone-launcher defence): these
// constants mirror manifest.json for this artifact and MUST be updated
// together with it on every redeploy (v9). Props provide identity.chainId
// only — no factoryAddress and no manifest launcher address — so chain is
// asserted, while factory/launcher are shown as UNVERIFIED, never faked
// as verified. A chain mismatch renders a red warning; this component is
// read-only, so there is no claim/contribute button here to disable.
const EXPECTED_CHAIN_ID = 97;
const EXPECTED_FACTORY_ADDRESS = "0x3521852Ba2b6537888D5491e0A7abFf29592b6D9";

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
      pool?: string | null;
      boughtTokens?: string | null;
    }> | null;
  }>;
  messages: Record<string, string>;
  host: Readonly<{ redirect?(path: string): boolean }>;
};

export function Launcher({ context, messages }: LauncherProps) {
  const { launcherAddress, snapshot } = context;
  const chainId = context.identity?.chainId;
  const chainMismatch = chainId !== EXPECTED_CHAIN_ID;
  const status = snapshot?.launched === true ? messages.launched
    : snapshot?.cancelled === true ? messages.cancelled
    : snapshot ? messages.raising : messages.unknown;
  const rows: Array<[string, string]> = [
    [messages.status, status],
    [messages.chainId ?? "Chain id", `${chainId ?? "-"} (${messages.expectedChain ?? "expected"} ${EXPECTED_CHAIN_ID})`],
    // Factory cannot be asserted from props: display the manifest value
    // explicitly labelled unverified instead of pretending a check ran.
    [messages.factoryAddress ?? "Factory (manifest, unverified)", `${EXPECTED_FACTORY_ADDRESS} — UNVERIFIED`],
    [messages.raised, snapshot?.raised ?? messages.unknown],
    [messages.targetRaise, snapshot?.targetRaise ?? messages.unknown],
    [messages.saleDeadline, snapshot?.saleDeadline ?? messages.unknown],
    [messages.boughtTokens, snapshot?.boughtTokens ?? messages.unknown],
  ];
  if (snapshot?.token) rows.push([messages.token, snapshot.token]);
  if (snapshot?.pool) rows.push([messages.pool, snapshot.pool]);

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
