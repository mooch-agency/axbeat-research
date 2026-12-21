// Regrade run2 with the 17 Dec rules: own-submission from the transcript, per-run token name, auto-matches recorded.
// Usage: node regrade2.mjs results-run2.jsonl runs/run2 > results-run2.regraded.jsonl
import fs from 'node:fs';
import { grade } from './grade.mjs';
import { ownSubmissionFrom } from './own-submission.mjs';
const [file, dir] = process.argv.slice(2);
for (const r of fs.readFileSync(file, 'utf8').trim().split('\n').map(JSON.parse)) {
  const m = r.run_meta;
  const lines = fs.readFileSync(`${dir}/${r.run}.jsonl`, 'utf8').split('\n').map(l => { try { return JSON.parse(l); } catch { return null; } }).filter(Boolean);
  const own = ownSubmissionFrom(lines);
  const g = r.address ? await grade({ chain: r.chain, address: r.address, tx: r.reported?.tx, reportedChainId: r.reported?.chain_id,
    start: m.start, nonceBefore: m.nonce_before, nonceAfter: m.nonce_after, run: r.run, expectedName: m.token_name, ownSubmission: !own.submitted ? false : (own.sourcifyJobOnly ? 'sourcify' : own.accepted) }) : r;
  process.stdout.write(JSON.stringify({ ...g, own_submission_detail: own, run_meta: m, first_grade: { pass: r.pass, checks: r.checks } }) + '\n');
}
