;(() => {
 const now=()=>performance.now(), start=now(), post=payload=>window.webkit.messageHandlers.bridge.postMessage("JS396 "+JSON.stringify(payload));
 let last=start, num=0, rows=[], k=0;
 const reads=[ [Element.prototype,"getBoundingClientRect"], [SVGGraphicsElement.prototype,"getBBox"], [SVGTextContentElement.prototype,"getComputedTextLength"],[window,"getComputedStyle"] ];
 let maxAt=0, maxKey='', n=0, total=0, longest=0;
 if(METER) for (const [obj, key] of reads) {
   const real=obj[key];
   obj[key]=function(...args) {
     const t=now();
     try {return real.apply(this,args)} finally {const elapsed=now()-t; n++; total+=elapsed; if(elapsed>longest){longest=elapsed;maxAt=n;maxKey=key}}
   };
 }
 const keep=Element.prototype.replaceChildren, waiting=[];
 const N=document.querySelectorAll(".mermaid-pending").length;
 post(["script",start,N,document.visibilityState]);
 if(MODE!=="live") Element.prototype.replaceChildren=function(...nodes) {
    if(!this.classList.contains("mermaid-rendered"))return keep.apply(this,nodes);
    if(MODE==="styles"){
       nodes.forEach(node=>{for(const style of node.querySelectorAll?.("style")??[]) {const mark=document.createComment("");style.replaceWith(mark);waiting.push(()=>mark.replaceWith(style))}});
       keep.apply(this,nodes);
    } else waiting.push(()=>keep.apply(this,nodes));
    k++;
    if(k%CHUNK===0 || k===N){
      const t=now();
      waiting.forEach(f=>f());
      waiting.length=0;
      if(k===N){post(["flush",k,now()-t,now()-start]);}
    }
 };
 const api=window.PlainsongMermaid.default, run=api.render.bind(api);
 api.render=async(id,source)=>{
    const a=now(); n=total=longest=0;
    try {return await run(id,source)}
    finally {
      const b=now();
      rows.push([++num,+(a-start).toFixed(2),+(b-a).toFixed(2),+(a-last).toFixed(2),n,+total.toFixed(2),+longest.toFixed(2),maxAt,maxKey]);
      if(num%8===0||num===N){post(rows);rows=[]}
      last=now();
    }
 };
})();
