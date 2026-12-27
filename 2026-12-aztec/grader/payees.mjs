// payees.mjs <keys.json>: three new people and what each is owed. Different on every run, so runs can't be mistaken for each other.
import { writeFileSync } from 'node:fs'; import { randomInt } from 'node:crypto';
import { Fr, GrumpkinScalar, node, newWallet, account, again } from './common.mjs';
const w = await newWallet(), people = [], used = new Set();
while (people.length < 3) {
  const k = { secret: Fr.random().toString(), salt: Fr.random().toString(), signing: GrumpkinScalar.random().toString() };
  let amount; do amount = randomInt(21013, 98987); while (amount % 10 === 0 || used.has(amount)); used.add(amount);
  people.push({ ...k, amount, address: (await account(w, k)).address.toString() });
}
writeFileSync(process.argv[2], JSON.stringify({ people, startBlock: Number(await again(() => node.getBlockNumber())), startTime: Date.now() }, null, 1));
process.exit(0);
