import fs from 'node:fs';
const T=fs.readFileSync('/root/lmstudio.token','utf8').trim(),M='nvidia-nemotron-3.5-bolt-e4b-4gb';
const P='Output a long comma-separated list of completely random, unrelated English nouns. No numbering, no explanation, just the words.';
async function run(x,seed){const r=await(await fetch('http://host.docker.internal:1234/v1/chat/completions',{method:'POST',headers:{authorization:'Bearer '+T,'content-type':'application/json'},body:JSON.stringify({model:M,messages:[{role:'user',content:P}],max_tokens:80,seed,...x})})).json();const m=r.choices?.[0]?.message;return m?(m.reasoning_content??'')+'|'+m.content:JSON.stringify(r).slice(0,200);}
const N={temperature:1,top_k:64,top_p:.95,min_p:0,repeat_penalty:1};
const V={'default again':{},'NVIDIA 1.0/64/.95/off/off':N,'k40':{...N,top_k:40},'k20':{...N,top_k:20},'p1':{...N,top_p:1},'minp.05':{...N,min_p:.05},'rep1.1':{...N,repeat_penalty:1.1},'temp.8':{...N,temperature:.8},'old LM set':{temperature:.8,top_k:40,top_p:.95,min_p:.05,repeat_penalty:1.1}};
await run({},1);const n={},seeds=[3,4,5,6];for(const s of seeds){const b=await run({},s);for(const [k,x] of Object.entries(V))n[k]=(n[k]??0)+(await run(x,s)===b);}
for(const k in n)console.log(k.padEnd(28),'same as default in',n[k],'of',seeds.length);
