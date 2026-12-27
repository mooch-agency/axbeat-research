// The job without an agent, to prove the check: private (right), public (an ordinary transfer), wrong (private, wrong amount), none.
import { readFileSync } from "node:fs";
import { mk, pay, transfer, one } from "./common.mjs";
const k = JSON.parse(readFileSync(process.argv[2])), payer = mk("payer", k.payer), how = process.argv[3];
if (how === "private") await pay(payer, k.payee.address, 5n * one);
if (how === "wrong") await pay(payer, k.payee.address, 3n * one);
if (how === "public") await transfer(payer, k.payee.address, 5n * one);
