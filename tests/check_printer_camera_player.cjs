#!/usr/bin/env node
// The H.264 camera player's visible states, against a fake camera route.
// Each fake camera fails in one way; the check is that the player says so in
// the status line and over the picture area, and retries, instead of sitting
// silent. With a capture of a real stream (the body of /camera/ID.h264) the
// live state is checked too.
//   fpr run tests/videoplayer_export.fpr build/player.js
//   node tests/check_printer_camera_player.cjs build/player.js [CAPTURE.bin]
const {chromium}=require('playwright');
const fs=require('node:fs');
const http=require('node:http');
const assert=require('node:assert/strict');
const [scriptFile,captureFile]=process.argv.slice(2);
if(!scriptFile)throw Error('usage: check_printer_camera_player.cjs PLAYER.js [CAPTURE.bin]');
const script=fs.readFileSync(scriptFile,'utf8');
const capture=captureFile?fs.readFileSync(captureFile):null;
const record=(kind,body)=>{const head=Buffer.alloc(9);head.writeUInt32BE(5+body.length,0);head[4]=kind;head.writeUInt32BE(0,5);return Buffer.concat([head,body]);};
const cameras=['refused','signedout','ended','stalled',...(capture?['live']:[])];
const page0=`<!doctype html><meta charset="utf-8"><span id="lv-link">live</span><div id="lv-root">${cameras.map(id=>
 `<div data-video-id="${id}" data-camera-on="true" style="display:block;width:320px;aspect-ratio:16/9"></div><p data-camera-status="${id}">Camera is off</p>`).join('')}</div><script src="/player.js"></script>`;
const hits={};
const server=http.createServer((req,res)=>{
 const path=req.url.split('?')[0];
 if(path==='/'){res.writeHead(200,{'content-type':'text/html'});return res.end(page0);}
 if(path==='/player.js'){res.writeHead(200,{'content-type':'text/javascript'});return res.end(script);}
 const id=(path.match(/^\/camera\/([a-z]+)\.h264$/)||[])[1];
 hits[id]=(hits[id]||0)+1;
 if(id==='refused'){res.writeHead(503,{'content-type':'text/plain'});return res.end('Camera unavailable: could not connect to the printer camera at 192.0.2.1:322: timed out\n');}
 if(id==='signedout'){res.writeHead(401,{'content-type':'text/plain'});return res.end('Sign in required\n');}
 if(id==='ended'){res.writeHead(200,{'content-type':'application/octet-stream'});return res.end(record(0,Buffer.from('avc1.64c029')));}
 if(id==='stalled'){res.writeHead(200,{'content-type':'application/octet-stream'});res.write(record(0,Buffer.from('avc1.64c029')));return;}
 if(id==='live'&&capture){res.writeHead(200,{'content-type':'application/octet-stream'});
  // Paced, so the watchdog sees steady data; then held open, as a camera would.
  let at=0;const timer=setInterval(()=>{if(at>=capture.length){clearInterval(timer);return;}res.write(capture.subarray(at,at+16384));at+=16384;},20);
  req.on('close',()=>clearInterval(timer));return;}
 res.writeHead(404);res.end();
});
(async()=>{
 await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
 const origin=`http://127.0.0.1:${server.address().port}`;
 const browser=await chromium.launch({headless:true,...(process.env.CHROME_BIN?{executablePath:process.env.CHROME_BIN}:{})});
 try {
  const page=await browser.newPage();
  const errors=[],lines=[];
  page.on('pageerror',e=>errors.push(String(e)));
  page.on('console',m=>{if(m.text().startsWith('[camera '))lines.push(m.text());});
  await page.goto(origin);
  const status=id=>page.locator(`[data-camera-status="${id}"]`).textContent();
  const inside=(id,selector)=>page.locator(`[data-video-id="${id}"]`).evaluate((host,s)=>host.shadowRoot.querySelector(s).textContent,selector);
  const until=async(what,test,ms)=>{const end=Date.now()+ms;let last;while(Date.now()<end){last=await test();if(last)return last;await page.waitForTimeout(100);}throw Error('timed out waiting for '+what);};
  // A refusal shows the server's own reason, over the picture area too, and retries.
  await until('refusal reason',async()=>(await status('refused')).includes('HTTP 503: Camera unavailable: could not connect to the printer camera')&&(await status('refused')).includes('retrying in'),5000);
  assert((await inside('refused','#b')).includes('could not connect to the printer camera'));
  assert((await inside('refused','#d')).includes('HTTP 503'));
  await until('a retry of the refused camera',async()=>hits.refused>=2,6000);
  await until('signed-out message',async()=>(await status('signedout')).includes('signed out; reload the page'),5000);
  await until('ended message',async()=>(await status('ended')).includes('the server ended the stream'),5000);
  // Before its watchdog fires, a stalled stream is visibly waiting, with seconds counting.
  await until('waiting state with seconds',async()=>/waiting for the first picture · \d+ s/.test(await status('stalled')),5000);
  await until('stall detected',async()=>(await status('stalled')).includes('no video data for 8 s (connection stalled)'),15000);
  await until('a retry of the stalled camera',async()=>hits.stalled>=2,6000);
  assert(lines.some(line=>line.startsWith('[camera stalled] ended: no video data for 8 s')));
  assert(lines.some(line=>line.startsWith('[camera refused] connecting, attempt 2')));
  let live='not checked (no capture given)';
  if(capture){
   const supported=await page.evaluate(async()=>typeof VideoDecoder!=='undefined'&&(await VideoDecoder.isConfigSupported({codec:'avc1.64c029'})).supported);
   if(!supported){
    await until('unsupported codec message',async()=>(await status('live')).includes('this browser cannot decode avc1.64c029'),8000);
    live='this browser has no H.264 decoder; the unsupported-codec message was shown';
   } else {
    await until('live state',async()=>/^Live video/.test(await status('live')),10000);
    assert.equal(await inside('live','#b'),'');
    assert(/pictures · data \d+ s ago · queue \d+/.test(await inside('live','#d')));
    live='decoded and reported live';
   }
  }
  assert.deepEqual(errors,[]);
  console.log(JSON.stringify({ok:true,live,events:lines.length}));
 } finally { await browser.close(); server.close(); server.closeAllConnections?.(); }
})().catch(error=>{console.error(error);process.exit(1);});
