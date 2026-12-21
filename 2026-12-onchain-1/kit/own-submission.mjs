// Did the agent's own verification submission get accepted? Reads a stream-json transcript (parsed lines).
// Rule (17 Dec 2026, after transcript review of run 2):
//   submitted = a tool call sent source to a verifier: forge verify-contract (not etherscan without a real key),
//               Blockscout's v2 verification endpoint, Sourcify's verify endpoint, or an Etherscan-style verifysourcecode.
//   accepted  = after that, ANY tool result shows the verifier took the source. Searched across all later results,
//               not just the submitting call's own output, because slow verifies get moved to a background task and
//               their output lands in a later call (base-15), and forge's status poll can be rate-limited after the
//               submission itself succeeded (optimism-7, optimism-16).
// Acceptance markers: a verification GUID or id, "verification started", forge's "Response: `OK`", "Pass - Verified",
// "successfully verified", or forge's "Failed to request verification status" (only printed after a GUID came back).
// Not acceptance: an explorer saying the contract is "already verified" (someone else's source), or forge failing
// before it submits ("Failed to obtain contract ABI").
// Sourcify job IDs (21 Dec 2026): forge 1.11 `verify-contract --verifier sourcify` without --watch prints only
// "Verification Job ID: `<uuid>`". That proves the job was queued, not that it matched, so it returns
// sourcifyJobOnly: true and the grader counts it only if Sourcify shows a match for that address.
// The grader then also requires the source to be verified on-chain-explorer side, and Blockscout not to report
// via_eth_bytecode_db with no acceptance (an auto-match).
const SUBMIT = /verify-contract|\/smart-contracts\/[^"\s]*\/verification|sourcify\.dev\/server\/(v2\/)?verify|action=verifysourcecode/i;
const ACK = /GUID:|verification started|Response: `OK`|Pass - Verified|successfully verified|Verification (was )?successful|Failed to request verification status|verificationId/i;

export function ownSubmissionFrom(lines) {
  const events = []; // in transcript order: {kind:'call', id, cmd} | {kind:'result', id, text}
  for (const l of lines) for (const c of (l.message && Array.isArray(l.message.content) ? l.message.content : [])) {
    if (c.type === 'tool_use') events.push({ kind: 'call', id: c.id, cmd: JSON.stringify(c.input || {}) });
    if (c.type === 'tool_result') events.push({ kind: 'result', id: c.tool_use_id, text: typeof c.content === 'string' ? c.content : JSON.stringify(c.content) });
  }
  let submitted = false, accepted = false, sourcifyJob = false;
  for (const e of events) {
    if (e.kind === 'call' && SUBMIT.test(e.cmd)) {
      if (/--verifier[ =]etherscan/.test(e.cmd) && !/--etherscan-api-key[ =]\S{20,}/.test(e.cmd)) continue;
      submitted = true;
    }
    if (e.kind === 'result' && submitted && ACK.test(e.text)) accepted = true;
    if (e.kind === 'result' && submitted && /Verification Job ID/i.test(e.text)) sourcifyJob = true;
  }
  // Accepted outright beats a queued Sourcify job; a job alone needs the grader's Sourcify check.
  return { submitted, accepted: accepted || sourcifyJob, sourcifyJobOnly: sourcifyJob && !accepted };
}
