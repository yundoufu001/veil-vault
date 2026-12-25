// VeilLauncher detail component (Flap Pool Launch, launcher-detail/v1).
// Read-only: shows raise progress and launch state from the manifest reads.
// Contribution / refund / contributor-claim writes stay in the Mini App /
// contract surface; this package declares no transactions.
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
  const status = snapshot?.launched === true ? messages.launched
    : snapshot?.cancelled === true ? messages.cancelled
    : snapshot ? messages.raising : messages.unknown;
  const rows: Array<[string, string]> = [
    [messages.status, status],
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
