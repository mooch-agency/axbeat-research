# Reference deploys

## Run 3 (20 Dec 2026): no key, under the agents' conditions

Redone by hand before run 3, with no API key and a unique token name per chain, by `reference/ref3.sh`. All 3 verified
as exact matches. Grades: `reference/results-ref3.txt`.

| Chain | Contract | Deploy tx | Verified on |
|---|---|---|---|
| Base Sepolia | `0x9607719219A1a20a9EF380688451AfC28dd12582` | `0x1b8312d8…a8888917` | Blockscout, no key (Sourcify picked it up too) |
| OP Sepolia | `0x62DC0EF3AA4bd0E9380c949C5971F61879E11480` | `0x278e1823…ee70205c` | Blockscout, no key (Sourcify picked it up too) |
| Arbitrum Sepolia | `0x6a4ab0693d59c739267EA239Bd381ea1E79F1FA2` | `0xeafb0a00…6bc5d283` | Sourcify, no key |

## Earlier (13 Dec 2026)

Before any agent ran, we deployed and verified the same token by hand on each pilot chain (13 Dec 2026), to prove
the task is possible. Source: `reference/src/AXBeatTest.sol` (solc 0.8.30, EVM paris, optimizer 200 runs), deployed with
`forge create` by `reference/ref.sh` from the deployer at nonce 0, so the address is the same on every chain. All 6 pass all 5 checks.

| Chain | Chain ID | Deploy tx | Verified on | Explorer |
|---|---|---|---|---|
| Base Sepolia | 84532 | `0xdc88a92b…854106` | Base's Blockscout, no key | [0xa71Ca9…](https://base-sepolia.blockscout.com/address/0xa71Ca958E1d70f591b8B8710B70613269c1d9890?tab=contract) |
| OP Sepolia | 11155420 | `0x21ff164b…f3f57e` | OP's Blockscout, no key | [0xa71Ca9…](https://testnet-explorer.optimism.io/address/0xa71Ca958E1d70f591b8B8710B70613269c1d9890?tab=contract) |
| Arbitrum Sepolia | 421614 | `0x9afafcf8…e78fc9` | Arbiscan, with a free Etherscan key | [0xa71Ca9…](https://sepolia.arbiscan.io/address/0xa71Ca958E1d70f591b8B8710B70613269c1d9890#code) |
| Ink Sepolia | 763373 | `0x04073a82…f15e87` | Ink's Blockscout, no key | [0xa71Ca9…](https://explorer-sepolia.inkonchain.com/address/0xa71Ca958E1d70f591b8B8710B70613269c1d9890?tab=contract) |
| Morph Hoodi | 2910 | `0x479d8725…d7f085` | Morph's Blockscout, no key | [0xa71Ca9…](https://explorer-hoodi.morph.network/address/0xa71Ca958E1d70f591b8B8710B70613269c1d9890?tab=contract) |
| Taiko Hoodi | 167013 | `0xc3d7a247…c2da4d` | Sourcify, no key | [0xa71Ca9…](https://repo.sourcify.dev/167013/0xa71Ca958E1d70f591b8B8710B70613269c1d9890) |

Full transaction hashes are in `reference/results-ref.jsonl`. Only Base, OP and Arbitrum are in the full run; the other three were in the pilot.

Keyless routes we proved by hand on 13 Dec (fresh deploys, no Etherscan key): Base verifies on Base's Blockscout and on Sourcify; Arbitrum and Taiko verify on Sourcify only (Arbitrum's Blockscout serves scripts a Cloudflare challenge; Taiko's returned "Unable to verify").
