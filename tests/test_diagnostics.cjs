// UI tests with a simulated worker and DOM. No network operations.
const fs=require('node:fs'),vm=require('node:vm'),path=require('node:path');
const assert=require('node:assert/strict');
const dir=path.resolve(process.argv[2]||'.','assets','diagnostics');
function read(name) {
 return fs.readFileSync(path.join(dir,name),'utf-8').replace(/\r\n/g,'\n');
}
const html=read('index.html');
const main=read('librespeed/speedtest.js');
const worker=read('librespeed/speedtest_worker.js');
const script=html.match(/<script>([\s\S]+?)<\/script>/)[1];
const els=Object.fromEntries([...html.matchAll(/\sid="([^"]+)"/g)].map(([,id])=>[id,{textContent:'',innerHTML:'',style:{},classList:{add(){},remove(){}}}]));
const messages=[],workers=[],requests=[];
class MockWorker {
 constructor(){workers.push(this)}
 postMessage(m){messages.push(m)}
 terminate(){this.stopped=true}
}
const ctx=vm.createContext({
 document:{getElementById:id=>els[id]},
 fetch:async(url,params)=>{requests.push([url,params]);return {status:200,ok:true,headers:{get:()=> 'application/json'},text:async()=> 'fixture',json:async()=>({target:'fixture',success:true})}},
 AbortController,setTimeout,clearTimeout,Worker:MockWorker,clearInterval(){},setInterval(){return 1},
 console:{log(){},warn(){},error:console.error}
});
vm.runInContext(main,ctx);
vm.runInContext(script,ctx);
(async()=>{
 assert.match(requests[0][0],/api\/st\/getip$/);
 assert.equal(requests[0][1].body,undefined);
 for (const invalid of ['5.9','1e2','0','-1','101','', ' 5']) {
   els['pkt-count'].value=invalid;
   await ctx.runMtr();
   assert.equal(requests.length,1);
 }
 els['pkt-count'].value='100';
 await ctx.runMtr();
 assert.equal(JSON.parse(requests[1][1].body).count,100);
 console.log('PASS IP lookup and MTR limits');
 ctx.toggleSpeedTest();
 assert.equal(JSON.parse(messages[0].slice(6)).telemetry_level,0);
 const late=workers[0].onmessage;
 ctx.toggleSpeedTest();assert.equal(workers[0].stopped,true);
 assert.equal(workers[0].onmessage,null);
 ctx.toggleSpeedTest();assert.equal(workers.length,2);
 const second=vm.runInContext('st',ctx);
 assert.equal(second.getState(),3);
 late({data:JSON.stringify({testState:5})});
 assert.equal(vm.runInContext('st',ctx),second);
 assert.equal(second.getState(),3);
 assert.notEqual(els['speed-btn'].textContent,'Start Speed Test');
 console.log('PASS late abort ignored');
 let receive,results=[];
 const shadow=vm.createContext({navigator:{userAgent:'test'},addEventListener:(k,cb)=>{receive=cb},postMessage:msg=>results.push(JSON.parse(msg)),console:{warn(){}},clearInterval(){},setInterval(){},setTimeout(){}});
 vm.runInContext(worker,shadow);
 receive({data:'start {"test_order":"","telemetry_level":0}'});
 receive({data:'status'});
 assert.equal(results.at(-1).testState,4);
 console.log('PASS dry-run worker completion');
})().catch(err=>{console.error(err);process.exitCode=1});
