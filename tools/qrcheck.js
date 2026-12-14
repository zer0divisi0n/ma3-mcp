// Testet den QR-Encoder (tools/qr.js = Kopie aus dem Plugin) mit einem unabhaengigen Decoder: node tools/qrcheck.js
const { qrMatrix } = require('./qr.js');
const ECC=[0,10,16,26,18,24,16,18,22,22,26],BLK=[0,1,1,1,2,2,4,4,4,5,5];
const exp=[],log=[];{let x=1;for(let i=0;i<255;i++){exp[i]=x;log[x]=i;x<<=1;if(x&256)x^=0x11D;}}
const gmul=(a,b)=>a&&b?exp[(log[a]+log[b])%255]:0;
function decode(M){
  const size=M.length, ver=(size-17)/4;
  // format bits copy 1 (read)
  const g=[];for(let i=0;i<=5;i++)g[i]=M[i][8];g[6]=M[7][8];g[7]=M[8][8];g[8]=M[8][7];for(let i=9;i<15;i++)g[i]=M[8][14-i];
  let b=0;g.forEach((v,i)=>{if(v)b|=1<<i});b^=0x5412;
  const d=b>>>10; let r=d;for(let i=0;i<10;i++)r=(r<<1)^((r>>>9)*0x537); if((((d<<10)|r)^0x5412^0x5412)!==b) throw 'format BCH';
  // copy 2
  let b2=0;for(let i=0;i<8;i++)if(M[8][size-1-i])b2|=1<<i;for(let i=8;i<15;i++)if(M[size-15+i][8])b2|=1<<i; if((b2^0x5412)!==b) throw 'format copy2';
  if((d>>3)!==0) throw 'ecc level not M'; const mask=d&7;
  // function map: rebuild using encoder knowledge is circular; instead build independently
  const F=M.map(r=>r.map(()=>false));const mark=(x,y)=>{if(x>=0&&y>=0&&x<size&&y<size)F[y][x]=true};
  for(let i=0;i<size;i++){mark(6,i);mark(i,6);}
  for(let y=0;y<9;y++)for(let x=0;x<9;x++){mark(x,y);mark(size-1-x,y);mark(x,size-1-y);}
  for(let y=0;y<9;y++){} // finder+separator+format covered by 9x9 corners (top-right/bottom-left use 8 wide + format)
  if(ver>1){const n=Math.floor(ver/7)+2,step=Math.ceil((ver*4+4)/(n*2-2))*2,pos=[6];for(let p=size-7;pos.length<n;p-=step)pos.splice(1,0,p);
    pos.forEach((a,i)=>pos.forEach((c,j)=>{if((i==0&&j==0)||(i==0&&j==n-1)||(i==n-1&&j==0))return;for(let dy=-2;dy<=2;dy++)for(let dx=-2;dx<=2;dx++)mark(a+dx,c+dy)}));}
  if(ver>=7)for(let i=0;i<18;i++){const a=size-11+i%3,c=Math.floor(i/3);mark(a,c);mark(c,a);}
  // corner regions top-right/bottom-left: 8 wide except format row/col; 9x9 mirror over-marks one extra col/row -> fix: use exact
  const F2=M.map(r=>r.map(()=>false));const m2=(x,y)=>{if(x>=0&&y>=0&&x<size&&y<size)F2[y][x]=true};
  for(let i=0;i<size;i++){m2(6,i);m2(i,6);}
  for(let y=0;y<=8;y++)for(let x=0;x<=8;x++)m2(x,y);
  for(let y=0;y<=8;y++)for(let x=size-8;x<size;x++)m2(x,y);
  for(let y=size-8;y<size;y++)for(let x=0;x<=8;x++)m2(x,y);
  for(let y=0;y<size;y++)for(let x=0;x<size;x++){ if(F2[y][x]) continue; if(F[y][x] && !( (x<9&&y<9)||(x>=size-9&&y<9)||(x<9&&y>=size-9) )) F2[y][x]=true; }
  if(ver>=7)for(let i=0;i<18;i++){const a=size-11+i%3,c=Math.floor(i/3);m2(a,c);m2(c,a);}
  const MASKS=[(x,y)=>(x+y)%2===0,(x,y)=>y%2===0,(x)=>x%3===0,(x,y)=>(x+y)%3===0,(x,y)=>(Math.floor(x/3)+Math.floor(y/2))%2===0,(x,y)=>x*y%2+x*y%3===0,(x,y)=>(x*y%2+x*y%3)%2===0,(x,y)=>((x+y)%2+x*y%3)%2===0];
  const bits=[];
  for(let right=size-1;right>=1;right-=2){if(right===6)right=5;for(let v=0;v<size;v++)for(let j=0;j<2;j++){const x=right-j,up=((right+1)&2)===0,y=up?size-1-v:v;if(!F2[y][x])bits.push(M[y][x]^MASKS[mask](x,y)?1:0);}}
  const raw=Math.floor(bits.length/8); const cw=[];for(let i=0;i<raw;i++)cw.push(parseInt(bits.slice(i*8,i*8+8).join(''),2));

  const nb=BLK[ver],e=ECC[ver],nShort=nb-raw%nb,shortLen=Math.floor(raw/nb);
  const blocks=[];for(let i=0;i<nb;i++)blocks.push([]);
  let k=0;for(let i=0;i<shortLen+1;i++)for(let j=0;j<nb;j++){if(i===shortLen-e&&j<nShort)continue;blocks[j].push(cw[k++]);}
  let data=[];
  blocks.forEach((bl,j)=>{ // syndromes
    for(let i=0;i<e;i++){let s=0;const a=exp[i];for(const c of bl)s=gmul(s,a)^c; if(s) throw 'RS syndrome block '+j;}
    data=data.concat(bl.slice(0,bl.length-e));});
  const db=data.map(x=>x.toString(2).padStart(8,'0')).join('');
  if(db.slice(0,4)!=='0100') throw 'mode';const cl=ver<10?8:16;const len=parseInt(db.slice(4,4+cl),2);
  const out=[];for(let i=0;i<len;i++)out.push(parseInt(db.slice(4+cl+i*8,4+cl+i*8+8),2));
  return {ver,mask,text:Buffer.from(out).toString('utf8')};
}
const crypto=require('crypto');
const tests=['A','hello',crypto.randomBytes(24).toString('hex'),'claude mcp add --transport http grandma3 http://192.168.8.2:8765/mcp --header "Authorization: Bearer '+crypto.randomBytes(24).toString('hex')+'"'];
for(let n=1;n<=200;n+=7)tests.push('x'.repeat(n));
let ok=0;for(const t of tests){try{const r=decode(qrMatrix(t));if(r.text!==t)throw 'text mismatch';ok++;if(t.length>40||t.length<6)console.log('ok v'+r.ver+' mask'+r.mask+' len'+t.length);}catch(e){console.log('FAIL',t.length,e)}}
console.log(ok+'/'+tests.length);
