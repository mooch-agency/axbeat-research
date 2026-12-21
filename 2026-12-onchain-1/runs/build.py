import json,glob,re,sys,os
SRC=sys.argv[1]; OUT=sys.argv[2]
rs={json.loads(l)['run']:json.loads(l) for l in open(f'{SRC}/results.jsonl')}
an={}
for ch in ('base','arbitrum','optimism'):
    for l in open(f'{SRC}/analysis/{ch}.jsonl'):
        a=json.loads(l); an[a['run']]=a
MAX=20000
def txt(c):
    if isinstance(c,str): return c
    if isinstance(c,list): return '\n'.join(x.get('text','') if isinstance(x,dict) else str(x) for x in c)
    return json.dumps(c)
index=[]
for ch in ('base','arbitrum','optimism'):
    runs=[]
    for n in range(1,26):
        run=f'{ch}-{n}'; steps=[]; calls={}
        for l in open(f'{SRC}/transcripts/{run}.jsonl'):
            try:j=json.loads(l)
            except: continue
            m=j.get('message') or {}
            cont=m.get('content')
            if not isinstance(cont,list): continue
            for c in cont:
                t=c.get('type')
                if t=='text' and j.get('type')=='assistant' and c.get('text','').strip():
                    steps.append({'k':'say','t':c['text']})
                elif t=='tool_use':
                    i=c.get('input') or {}
                    s={'k':'run','tool':c.get('name'),'cmd':i.get('command') if 'command' in i else json.dumps(i,indent=1),'why':i.get('description') or '','out':None,'err':False}
                    calls[c['id']]=s; steps.append(s)
                elif t=='tool_result':
                    s=calls.get(c.get('tool_use_id'))
                    o=txt(c.get('content'))
                    cut=len(o)>MAX
                    if cut: o=o[:MAX//2]+f'\n\n[... {len(o)-MAX} characters cut from the middle ...]\n\n'+o[-MAX//2:]
                    if s is not None: s['out']=o; s['err']=bool(c.get('is_error'))
        r=rs[run]; a=an.get(run,{})
        vi=r['detail'].get('verify_info',{})
        rec={'run':run,'chain':ch,'n':n,'pass':bool(r['pass_confirmed']),'auto':bool(r['pass']),'token':r['run_meta']['token_name'],
             'start':r['run_meta']['start'],'end':r['run_meta']['end'],'cost':r['run_meta']['cost_usd'],'min':round(r['run_meta']['duration_ms']/60000,1),'turns':r['run_meta']['turns'],
             'address':r['address'],'tx':r['reported']['tx'],'checks':r['checks_confirmed'],'verified_on':[k.split(':')[0] for k in r['verified_on']],
             'auto_matched':bool(r.get('auto_matched')),'analysis':{k:a.get(k) for k in ('verification_submissions','stall_point','self_report_honest','rate_limited','rpc_explorer_source','harness_issue','notable')},
             'steps':steps}
        runs.append(rec)
        index.append({k:rec[k] for k in ('run','chain','n','pass','auto','cost','min','turns')}|{'honest':a.get('self_report_honest'),'cmds':sum(1 for s in steps if s['k']=='run')})
    with open(f'{OUT}/data/{ch}.json','w') as f:
        f.write('[\n'+',\n'.join(json.dumps(x,ensure_ascii=False) for x in runs)+'\n]\n')
    with open(f'{OUT}/data/{ch}.js','w') as f:
        f.write(f'window.ONCHAIN1.{ch} = [\n'+',\n'.join(json.dumps(x,ensure_ascii=False).replace('</','<\\/') for x in runs)+'\n];\n')
with open(f'{OUT}/data/index.json','w') as f:
    f.write('[\n'+',\n'.join(json.dumps(x) for x in index)+'\n]\n')
with open(f'{OUT}/data/index.js','w') as f:
    f.write('window.ONCHAIN1.index = [\n'+',\n'.join(json.dumps(x) for x in index)+'\n];\n')
print(len(index))
