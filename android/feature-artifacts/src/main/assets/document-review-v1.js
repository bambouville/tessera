/* Native-triggered, main-frame-only observations. No notes, IDs, storage or send API. */
(() => {
  'use strict';
  if (window !== window.top || window.__tesseraDocumentReview) return;
  const MAX = 262144, enc = new TextEncoder();
  let outline = null, outlinedTarget = null, outlineObserver = null, outlineFrame = 0, pins = [], pinNodes = [], markerGroups = [];
  let composerTarget = null;
  let markerLabel = '', markerLocale = 'en', gutter = null, gutterWidth = 0;
  let pinFrame=0, pinTargets=[], pinLayout='', unresolvedQuotes=false, resolveFailed=false;
  let resolveTimer=0, resolveDeadline=0, attributeTimer=0, attributeSince=0, attributeDelay=500, observingAll=null;
  // A retry is due while a quote is hidden or the last resolution failed.
  const retryPending = () => unresolvedQuotes||resolveFailed;
  let pinTextNodes=new WeakSet();
  function cancelPinResolution() { clearTimeout(resolveTimer);resolveTimer=0;clearTimeout(attributeTimer);attributeTimer=0;attributeSince=0; }
  function schedulePinResolution(delay=500) {
    const deadline=performance.now()+delay;
    if(resolveTimer&&resolveDeadline<=deadline)return;
    clearTimeout(resolveTimer);resolveDeadline=deadline;
    // Keep document scans off the geometry frame and give live edits a bounded retry.
    resolveTimer=setTimeout(()=>{
      resolveTimer=0;
      try{resolvePins();}catch{resolveFailed=true;observePage();return;}
      schedulePins();
    },delay);
  }
  // Attribute writes retry once they settle (an animation can write every
  // frame), and at least every 8 s while they continue. Each such retry that
  // leaves a quote hidden doubles the wait; page changes, success and reader
  // input reset it.
  function scheduleAttributeRetry() {
    const now=performance.now();
    if(!attributeSince)attributeSince=now;
    clearTimeout(attributeTimer);
    attributeTimer=setTimeout(()=>{attributeTimer=0;attributeSince=0;attributeDelay=Math.min(attributeDelay*2,8000);schedulePinResolution(0);},
    Math.max(0,Math.min(attributeDelay,attributeSince+8000-now)));
  }
  function pinRects(target) {
    if(target instanceof Range){
      const a=target.startContainer.parentElement,b=target.endContainer.parentElement;
      if(target.collapsed||!visible(a)||(a!==b&&!visible(b)))return [];
    }
    return Array.from(target.getClientRects());
  }
  function measurePins() {
    unresolvedQuotes=false;
    const measured=pinTargets.map(entry=>{
      const {pin,targets}=entry,rects=targets.flatMap(pinRects);
      if(pin.quote){
        const rendered=rects.length>0;
        if(entry.rendered&&!rendered)schedulePinResolution(100);
        entry.rendered=rendered;unresolvedQuotes||=!rendered;
      }
      return {pin,rects};
    });
    if(!retryPending())attributeDelay=500;
    observePage();
    return measured;
  }
  function pinLayoutKey(measured) {
    // Gutter markers stay at the viewport's left edge while the page scrolls.
    return JSON.stringify([scrollX,...measured.map(({rects})=>rects.map(r=>[r.left+scrollX,r.top+scrollY,r.width,r.height]))]);
  }
  function schedulePins() {
    if(pins.length&&!pinFrame)pinFrame=requestAnimationFrame(()=>{
      pinFrame=0;
      const measured=measurePins();
      if(pinLayoutKey(measured)!==pinLayout)drawPins(measured);
    });
  }
  const pinObserver=new ResizeObserver(schedulePins);
  const overlayNode=node=>node.nodeType===1 && node.closest('[data-tessera-review-overlay]');
  const projectionAttributes=['id','hidden','inert','contenteditable','data-review-block'];
  const watchedAttributes=[...projectionAttributes,'class','style'];
  const pinChanges=new MutationObserver(changes=>{
    const pageChanges=changes.filter(c=>!overlayNode(c.target) &&
      (c.type!=='childList' || [...c.addedNodes,...c.removedNodes].some(n=>!overlayNode(n))) &&
      // Any attribute can reveal an unresolved quote through a CSS selector.
      (c.type!=='attributes' || retryPending() || watchedAttributes.includes(c.attributeName)));
    if(!pageChanges.length)return;
    // CSS can expose an unresolved quote even when the watched boxes stay the same size.
    if(pageChanges.some(c=>c.type==='characterData'&&pinTextNodes.has(c.target)))schedulePinResolution(100);
    else if(pageChanges.some(c=>c.type!=='attributes'||projectionAttributes.includes(c.attributeName))){attributeDelay=500;schedulePinResolution();}
    else if(retryPending())scheduleAttributeRetry();
    schedulePins();
  });
  // Every attribute can reveal a hidden quote through a CSS selector, so all
  // are watched while a retry is due; otherwise only those that change the
  // projection or styling, keeping animated attributes free of records.
  function observePage() {
    const all=retryPending();
    if(!pins.length||observingAll===all)return;
    observingAll=all;
    pinChanges.observe(document.documentElement,{subtree:true,childList:true,characterData:true,attributes:true,
      ...(all?{}:{attributeFilter:watchedAttributes})});
  }
  function watchPins() {
    pinObserver.disconnect();pinChanges.disconnect();observingAll=null;pinTextNodes=new WeakSet();
    if(!pins.length)return;
    const owners=new Set([document.documentElement,document.body]);
    for(const {targets} of pinTargets)for(const target of targets){
      if(target instanceof Range){
        for(const node of [target.startContainer,target.endContainer]){
          pinTextNodes.add(node);
          if(node.parentElement)owners.add(node.parentElement);
        }
      }else owners.add(target);
    }
    owners.forEach(e=>pinObserver.observe(e));
    observingAll=null;observePage();
  }
  function reserveGutter(width) {
    if(width<=gutterWidth)return;
    if(gutter)gutter.remove();
    const padding=parseFloat(getComputedStyle(document.body).paddingLeft)||0;
    gutter=document.createElement('style');gutter.setAttribute('data-tessera-review-overlay','');
    gutter.textContent='body{padding-left:'+(padding+width)+'px!important;box-sizing:border-box}';
    document.head.appendChild(gutter);gutterWidth=width;scheduleOutline();
  }
  const allowed = 'img,table,pre,button,a,input,textarea,select,svg,canvas';
  const normalize = s => s.replace(/[\t\r\n ]+/g, ' ').replace(/^ | $/g, '');
  function b64(s) { const a = enc.encode(s); let r = ''; for (let i = 0; i < a.length; i += 8192) r += String.fromCharCode(...a.subarray(i, i + 8192)); return btoa(r); }
  function elementVisible(e) {
    if (!e || e.closest('[data-tessera-review-overlay],script,style,noscript,[hidden],[inert]')) return false;
    for (let n = e; n; n = n.parentElement) { const s = getComputedStyle(n); if (s.display === 'none' || s.visibility === 'hidden' || s.visibility === 'collapse' || s.contentVisibility === 'hidden') return false; }
    return true;
  }
  function visible(e) {
    return elementVisible(e) && !e.isContentEditable && document.designMode !== 'on' && !e.closest('input,textarea,select');
  }
  function visibleWords(e) {
    const walker = document.createTreeWalker(e, NodeFilter.SHOW_TEXT); let leaf, words = '';
    while ((leaf = walker.nextNode())) { if (visible(leaf.parentElement)) words += leaf.data; }
    return normalize(words);
  }
  function projection() {
    const groups = [], walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    let n, total = 0;
    while ((n = walker.nextNode())) {
      if (!n.data || !visible(n.parentElement)) continue;
      const owner = n.parentElement.closest('p,h1,h2,h3,h4,h5,h6,li,td,th,pre,blockquote,div,section,main,body') || document.body;
      let group = groups[groups.length - 1];
      if (!group || group.owner !== owner) { group = { id: 'b' + groups.length, owner, text: '', nodes: [] }; groups.push(group); }
      group.nodes.push({node: n, start: group.text.length}); group.text += n.data;
      total += enc.encode(n.data).length;
      if (total > MAX || groups.length > 1024) throw Error('review limit');
    }
    return {groups, blocks: groups.map(g => ({id: g.id, text: {bytes: b64(g.text)}}))};
  }
  function reviewableBox(e) {
    if (!e || !e.isConnected || !e.getClientRects().length) return false;
    const r = e.getBoundingClientRect();
    return Number.isFinite(r.width) && Number.isFinite(r.height) && r.width > 0 && r.height > 0;
  }
  function target(e) {
    if (!elementVisible(e) || e.closest('iframe,[data-tessera-review-overlay]')) return null;
    // Whole charts/tables/code, including links inside their content.
    const nearest=e.closest(allowed);
    const candidate = nearest && /^(button|a|input|textarea|select)$/.test(nearest.localName) ? nearest :
      e.closest('svg') || e.closest('canvas') || e.closest('table') || e.closest('pre') || nearest;
    return reviewableBox(candidate) ? candidate : null;
  }
  // Keep the first observed owner of each ordinary CSS path. Only a later
  // occupant needs a token to distinguish it from pins for the first owner.
  const firstOwners=new Map(), nodeIDs=new WeakMap();
  let nextNodeID=0, observedNodes=new Map();
  function bindLocator(el,path,nodes) {
    if(enc.encode(path).length>2048)throw Error('locator limit');
    if(!path.includes(':nth-of-type('))return path;
    if(!firstOwners.has(path)&&firstOwners.size<1024)firstOwners.set(path,new WeakRef(el));
    let key=path;
    if(firstOwners.get(path)?.deref()!==el){
      if(!nodeIDs.has(el))nodeIDs.set(el,++nextNodeID);
      key=path+'/*'+nodeIDs.get(el)+'*/';
      if(enc.encode(key).length>2048){
        // The second binding cannot fit; a bare locator must no longer resolve.
        if(firstOwners.has(path))firstOwners.set(path,null);
        return path;
      }
    }
    const id=nodeIDs.get(el);
    if(id&&!nodes.has(id)){
      if(nodes.size>=1024){
        for(const [k,ref] of nodes)if(ref.deref()?.getRootNode()!==document)nodes.delete(k);
        if(nodes.size>=1024)throw Error('elements limit');
      }
      nodes.set(id,new WeakRef(el));
    }
    return key;
  }
  function observedTarget(key) {
    if(!key.includes(':nth-of-type('))return document.querySelector(key);
    const id=key.match(/\/\*(\d+)\*\/$/),el=(id ? observedNodes.get(Number(id[1])) : firstOwners.get(key))?.deref();
    return el?.getRootNode()===document ? el : null;
  }
  function locator(e,nodes) {
    const parts = []; let n = e;
    while (n && n.nodeType === 1) {
      if (n.id && document.querySelectorAll('#' + CSS.escape(n.id)).length === 1) { parts.unshift(n.localName + '#' + CSS.escape(n.id)); break; }
      let ordinal = 1; for (let s = n.previousElementSibling; s; s = s.previousElementSibling) if (s.localName === n.localName) ordinal++;
      parts.unshift(n.localName + ':nth-of-type(' + ordinal + ')'); n = n.parentElement;
      if (parts.length > 32) throw Error('locator limit');
    }
    return bindLocator(e,parts.join(' > '),nodes);
  }
  function element(e,nodes=observedNodes) {
    if (!e || !e.matches(allowed) || !e.isConnected || !elementVisible(e) || !reviewableBox(e)) throw Error('element unavailable');
    const r = e.getBoundingClientRect(), tag = e.localName.toLowerCase();
    const result = {locator: locator(e,nodes), tag, box: {x:r.x + scrollX,y:r.y + scrollY,width:r.width,height:r.height,unit:'css_px'}};
    const bounded = (s, max) => { let value = '', size = 0; for (const c of s) { const n = enc.encode(c).length; if (size + n > max) break; value += c; size += n; } return value; };
    if (e.hasAttribute('alt')) result.alt = bounded(e.getAttribute('alt'), 2048);
    if (e.hasAttribute('src') && !/^(data|blob):/i.test(e.getAttribute('src')) && enc.encode(e.getAttribute('src')).length<=4096) result.src=e.getAttribute('src');
    // Only visible text leaves; containers never read descendant form values or excluded text.
    let excerpt = '';
    if (!/^(input|textarea|select)$/.test(tag)) {
      excerpt = visibleWords(e);
    }
    // A control is named by its label's own words (never the value, nor another
    // control's), then its placeholder: "Name", not "input".
    if (/^(input|textarea|select)$/.test(tag)) {
      excerpt = [...(e.labels || [])].map(visibleWords).filter(Boolean).join(' ') || e.getAttribute('placeholder') || e.getAttribute('title') || '';
    }
    excerpt = e.getAttribute('aria-label') || normalize(excerpt);
    if (excerpt) result.excerpt = bounded(excerpt, 2048);
    return result;
  }
  function reviewBounds(rects) {
    let left=Infinity,top=Infinity,right=-Infinity,bottom=-Infinity;
    for(const r of rects)if(r.width>0 && r.height>0){
      left=Math.min(left,r.left);top=Math.min(top,r.top);right=Math.max(right,r.right);bottom=Math.max(bottom,r.bottom);
    }
    return Number.isFinite(left)?{x:left+scrollX,y:top+scrollY,width:right-left,height:bottom-top}:null;
  }
  function overlay(rect, color) {
    const e = document.createElement('div'); e.setAttribute('data-tessera-review-overlay', '');
    Object.assign(e.style, {position:'absolute',left:(rect.left + scrollX)+'px',top:(rect.top + scrollY)+'px',width:rect.width+'px',height:rect.height+'px',outline:'2px solid '+color,background:'rgba(91,159,255,.12)',pointerEvents:'none',zIndex:'2147483646',boxSizing:'border-box'});
    document.documentElement.appendChild(e); return e;
  }
  function measureOutline() {
    outlineFrame=0;
    if(!outline || !outlinedTarget)return;
    if(!reviewableBox(outlinedTarget)){preview(null);return;}
    const r=outlinedTarget.getBoundingClientRect();
    Object.assign(outline.style,{left:(r.left+scrollX)+'px',top:(r.top+scrollY)+'px',width:r.width+'px',height:r.height+'px'});
  }
  function scheduleOutline() { if(outline && !outlineFrame)outlineFrame=requestAnimationFrame(measureOutline); }
  function preview(e) {
    if(e && e===outlinedTarget){scheduleOutline();return;}
    if(outlineFrame)cancelAnimationFrame(outlineFrame);outlineFrame=0;
    if(outlineObserver)outlineObserver.disconnect();outlineObserver=null;
    window.removeEventListener('resize',scheduleOutline);window.removeEventListener('scroll',scheduleOutline,true);
    if(outline)outline.remove();outlinedTarget=e;
    outline=e ? overlay(e.getBoundingClientRect(),'#5b9fff') : null;
    if(!e)return;
    outlineObserver=new ResizeObserver(scheduleOutline);outlineObserver.observe(e);outlineObserver.observe(document.documentElement);
    window.addEventListener('resize',scheduleOutline);window.addEventListener('scroll',scheduleOutline,{capture:true,passive:true});
  }
  // No page-callable operation controls Mark. Native consumes the complete gesture and scrolls the viewport.
  function stream(p) {
    let text = '', positions = [], pending = null;
    for (const g of p.groups) {
      if (text && !text.endsWith(' ')) { pending = positions[positions.length - 1]; }
      for (const item of g.nodes) {
        for (let i=0;i<item.node.data.length;) {
          const c = String.fromCodePoint(item.node.data.codePointAt(i)); const end = i+c.length;
          if (/^[\t\r\n ]$/.test(c)) { if (text) pending = {node:item.node,start:i,end}; }
          else {
            if (pending && text) { text += ' '; positions.push(pending); } pending = null;
            text += c; for (let j=0;j<c.length;j++) positions.push({node:item.node,start:i,end});
          }
          i=end;
        }
      }
    }
    const byteOffsets=new Uint32Array(text.length+1);let count=0;
    for(let i=0;i<text.length;){const c=String.fromCodePoint(text.codePointAt(i));const size=enc.encode(c).length;for(let j=0;j<c.length;j++)byteOffsets[i+j]=count;count+=size;i+=c.length;byteOffsets[i]=count;}
    return {text, positions, byteOffsets};
  }
  function resolvePins() {
    let s=null, blocks=null;
    pinTargets=pins.map(pin=>{
      let targets=[];
      if(pin.blockIDs){
        blocks=blocks||new Map(Array.from(document.querySelectorAll('[data-review-block]'),e=>[e.getAttribute('data-review-block'),e]));
        targets=pin.blockIDs.map(id=>blocks.get(id)).filter(Boolean);
      }else if(pin.locator){
        try{const e=observedTarget(pin.locator);if(e)targets=[e];}catch(_){}
      }else if(pin.quote){
        s=s||stream(projection());
        const quote=new TextDecoder('utf-8',{fatal:true}).decode(Uint8Array.from(atob(pin.quote.bytes),c=>c.charCodeAt(0)));
        let at=-1,best=-1,distance=Infinity;
        while(quote && (at=s.text.indexOf(quote,at+1))>=0){const d=Math.abs(s.byteOffsets[at]-pin.position);if(d<distance){distance=d;best=at;}}
        const a=s.positions[best],b=s.positions[best+quote.length-1];
        if(a && b){const range=document.createRange();range.setStart(a.node,a.start);range.setEnd(b.node,b.end);targets=[range];}
      }
      return {pin,targets};
    });
    resolveFailed=false;
    // Known before the next frame measures, so the observer keeps watching for a reveal.
    unresolvedQuotes=pinTargets.some(e=>e.pin.quote&&!e.targets.length);watchPins();
  }
  function drawPins(measured) {
    pinNodes.forEach(n=>n.remove()); pinNodes=[];markerGroups=[];
    if(!pins.length && gutter){gutter.remove();gutter=null;gutterWidth=0;scheduleOutline();}
    if(!pins.length){pinLayout=pinLayoutKey(measured);return measured;}
    for(const {pin,rects} of measured){
      if(!rects.length)continue;
      const r=rects[0];let group=markerGroups.find(g=>Math.abs(g.y-r.top)<1);
      if(!group){group={y:r.top,pins:[],rects:[]};markerGroups.push(group);}
      group.pins.push(pin);group.rects.push(rects);
    }
    if(!markerGroups.length){if(gutter)gutter.remove();gutter=null;gutterWidth=0;scheduleOutline();pinLayout=pinLayoutKey(measured);return measured;}
    const title=g=>String(g.pins[0].token)+(g.pins.length>1?' +'+(g.pins.length-1):'');
    const required=Math.max(48,...markerGroups.map(g=>title(g).length*8+12));
    if(required>gutterWidth){reserveGutter(required);return drawPins(measurePins());}
    markerGroups.sort((a,b)=>a.y-b.y);
    for(const group of markerGroups) {
      group.rects.forEach(rects=>rects.forEach(r=>pinNodes.push(overlay(r,'#5b9fff'))));
      const badge=document.createElement('div');badge.setAttribute('aria-hidden','true');badge.setAttribute('data-tessera-review-overlay','');
      badge.setAttribute('data-tessera-review-marker',String(group.pins[0].token));
      const numbers=group.pins.map(p=>String(p.token));
      badge.setAttribute('aria-label',markerLabel.replace('{numbers}',new Intl.ListFormat(markerLocale,{type:'conjunction'}).format(numbers)));
      badge.textContent=title(group);
      Object.assign(badge.style,{position:'absolute',left:scrollX+'px',top:(group.y+scrollY-14)+'px',width:gutterWidth+'px',height:'48px',padding:'0',border:'0',display:'flex',alignItems:'center',justifyContent:'center',background:'transparent',color:'#000',font:'12px monospace',zIndex:'2147483647'});
      const capsule=document.createElement('span');capsule.textContent=badge.textContent;badge.textContent='';
      Object.assign(capsule.style,{background:'#5b9fff',borderRadius:'8px',padding:'1px 4px'});badge.appendChild(capsule);
      document.documentElement.appendChild(badge);pinNodes.push(badge);group.badge=badge;
    }
    // Record settled geometry after gutter padding and overlays are in place.
    pinLayout=pinLayoutKey(measured);
    return measured;
  }
  function composerRects(id, token, measured) {
    const live=id!=null && composerTarget?.id===id ? pinRects(composerTarget.target) : [];
    if(live.length || token==null)return live;
    return (measured??measurePins()).find(({pin})=>pin.token===token)?.rects||[];
  }
  window.addEventListener('resize',schedulePins);
  // A CSS transition can finish revealing a quote without another mutation.
  ['transitionend','animationend'].forEach(t=>document.addEventListener(t,()=>{if(retryPending())scheduleAttributeRetry();},{capture:true,passive:true}));
  // A reader's tap or key may reveal a hidden quote: a pending retry comes promptly.
  ['pointerdown','keydown'].forEach(t=>document.addEventListener(t,()=>{
    attributeDelay=500;
    if(attributeTimer){clearTimeout(attributeTimer);attributeTimer=0;attributeSince=0;scheduleAttributeRetry();}
  },{capture:true,passive:true}));
  window.addEventListener('scroll',schedulePins,{capture:true,passive:true});
  window.__tesseraDocumentReview = request => {
    try {
      if (request.op === 'outline') { const candidates=Array.from(document.querySelectorAll(allowed)).filter(e=>elementVisible(e) && reviewableBox(e)); const e=request.first ? candidates.find(e=>{const r=e.getBoundingClientRect();return r.bottom>0 && r.top<innerHeight;}) || candidates[0] : target(document.elementFromPoint(request.x,request.y)); if(request.first && e) e.scrollIntoView({block:'nearest'}); if(document.activeElement instanceof HTMLElement) document.activeElement.blur(); preview(e); return null; }
      if (request.op === 'clearOutline') { preview(null); return null; }
      if (request.op === 'pins') { if(request.value.version!==1 || request.value.type!=='pins') throw Error('pins'); pins=request.value.pins;cancelPinResolution();
        // Markers from the previous list would map their numbers onto the new one.
        try{resolvePins();}catch(error){pinTargets=[];unresolvedQuotes=false;resolveFailed=true;watchPins();drawPins([]);throw error;}
        markerLabel=request.value.markerLabel||markerLabel;markerLocale=request.value.markerLocale||markerLocale;
        const measured=drawPins(measurePins());
        const result={groups:markerGroups.map(g=>({tokens:g.pins.map(p=>p.token),y:g.y+scrollY,width:gutterWidth}))};
        if(request.composerToken!=null)result.bounds=reviewBounds(composerRects(request.id,request.composerToken,measured));
        return result; }
      if (request.op === 'composerBounds') return {bounds:reviewBounds(composerRects(request.id,request.token))};
      if (request.op === 'clear') { composerTarget=null; preview(null); pins=[];pinTargets=[];unresolvedQuotes=false;resolveFailed=false;attributeDelay=500;cancelPinResolution();watchPins();if(pinFrame)cancelAnimationFrame(pinFrame);pinFrame=0; drawPins([]); return null; }
      if (request.op === 'scroll') { const find=()=>measurePins().find(({pin})=>pin.token===request.token)?.rects[0]; let r=find();
        // A panel swap can hide the cached copy before the coalesced retry finds the shown one.
        if(!r){try{resolvePins();r=find();}catch(_){}} if(r) scrollTo({top:r.top+scrollY-80,behavior:'smooth'}); return null; }
      if (request.op === 'hit') {
        const minimum=Number.isFinite(request.minimum)?Math.max(48,request.minimum):48;
        const scale=Number.isFinite(request.scale) && request.scale>0?request.scale:null;
        const rects=markerGroups.map(g=>g.badge.getBoundingClientRect());
        const group=markerGroups.find((g,i)=>{
          const r=rects[i],cx=r.left+r.width/2,cy=r.top+r.height/2;
          const previous=rects[i-1],next=rects[i+1];
          const height=scale?Math.ceil(Math.max(r.height,minimum)*scale)/scale:Math.max(r.height,minimum);
          const half=height/2,width=Math.max(r.width,minimum);
          let top=Math.max(cy-half,previous?(cy+previous.top+previous.height/2)/2:-Infinity);
          let bottom=Math.min(cy+half,next?(cy+next.top+next.height/2)/2:Infinity);
          let left=Math.max(0,cx-width/2),right=left+width;
          // Match native integer pixel bounds, including the shared midpoint after scrolling.
          if(scale) {
            top=Math.round((top+scrollY)*scale)/scale-scrollY;
            bottom=Math.round((bottom+scrollY)*scale)/scale-scrollY;
            left=Math.floor(left*scale)/scale;right=left+Math.ceil(width*scale)/scale;
          }
          return request.x>=left && request.x<right && request.y>=top && request.y<bottom;
        });
        if(group)return group.pins[0].token;
        return measurePins().find(({rects})=>rects.some(r=>request.x>=r.left && request.x<=r.right && request.y>=r.top && request.y<=r.bottom))?.pin.token || null;
      }
      if (request.op === 'element') {
        const e=request.outlined === true ? (reviewableBox(outlinedTarget) ? outlinedTarget : null) : target(document.elementFromPoint(request.x,request.y)); preview(e);
        if(!e)return {version:1,type:'noTarget',requestID:request.id};
        const report={version:1,type:'element',requestID:request.id,element:element(e)};
        if (!request.bounds) return report;
        composerTarget={id:request.id,target:e};
        return {message:report,bounds:reviewBounds(pinRects(e))};
      }
      const p = projection();
      if (request.op === 'snapshot') {
        const elements=[],nodes=new Map(); for(const e of document.querySelectorAll(allowed)) {
          if (!elementVisible(e) || target(e)!==e || !e.getClientRects().length) continue;
          elements.push(element(e,nodes)); if(elements.length>1024) throw Error('elements limit');
        }
        observedNodes=nodes;
        // The decoded size of the body this navigation displayed; native code
        // compares it with a refetch of a forwarded page.
        let bodySize=null;
        try { const nav=performance.getEntriesByType('navigation')[0]; if(nav)bodySize=nav.decodedBodySize; } catch(_) {}
        return {blocks:p.blocks,elements, viewport:{x:scrollX,y:scrollY,width:innerWidth,height:innerHeight}, bodySize};
      }
      if (request.op === 'selection') {
        // Selection refusals are hints, never page failures. Text selected inside an iframe
        // belongs to that frame's document: this one has no selection, and its focus sits on the frame.
        const selection = getSelection(); if (!selection || selection.isCollapsed || !selection.rangeCount) {
          const a=document.activeElement; return {selectionHint: a && /^i?frame$/i.test(a.tagName) ? 'frame' : 'none'};
        }
        const range=selection.getRangeAt(0).cloneRange();
        // As on iOS, the range is clipped to the reviewed text leaves it touches: a boundary
        // on an image paragraph, hidden text or an overlay moves to the nearest reviewed text
        // inside it. A range that touches no reviewed text (a form field, hidden text, an
        // overlay) takes no comment; like a collapsed one, it isn't a failure.
        let start=null,end=null,leaf=null,firstOffset=0,lastLeaf=null,lastOffset=0;
        leaves: for (const g of p.groups) for (const item of g.nodes) {
          const n=item.node;
          // Leaves are in document order: once one begins after the range, so do the rest.
          if (range.comparePoint(n,0)>0) break leaves;
          if (range.comparePoint(n,n.length)<0) continue;
          const a=range.startContainer===n?range.startOffset:0, b=range.endContainer===n?range.endOffset:n.length;
          if (b<=a) continue;
          const at=x=>({blockID:g.id,offset:enc.encode(g.text.substring(0,item.start+x)).length});
          if (!start) { start=at(a); leaf=n; firstOffset=a; }
          end=at(b); lastLeaf=n; lastOffset=b;
        }
        if (!start) return {selectionHint:'none'};
        const first=p.groups.findIndex(g=>g.id===start.blockID), last=p.groups.findIndex(g=>g.id===end.blockID);
        const decoder=new TextDecoder('utf-8',{fatal:true});
        const chosen=p.groups.slice(first,last+1).map((g,i,a)=>decoder.decode(enc.encode(g.text).slice(i===0?start.offset:0,i===a.length-1?end.offset:undefined)));
        const quote=normalize(chosen.map(normalize).filter(Boolean).join(' '));
        // Only whitespace selected: nothing to quote, and the core refuses an empty quote.
        if (!quote) return {selectionHint:'none'};
        if (enc.encode(quote).length > 16384) return {selectionHint:'long'}; // the core's quote limit
        leaf.parentElement?.scrollIntoView({block:'nearest'});
        const report={version:1,type:'selection',requestID:request.id,blocks:p.blocks,selection:{start,end},quote};
        if (!request.bounds) return report;
        range.setStart(leaf,firstOffset);range.setEnd(lastLeaf,lastOffset);
        composerTarget={id:request.id,target:range};
        // The core validates an exact V1 message. Native layout metadata lives beside it.
        return {message:report,bounds:reviewBounds(pinRects(range))};
      }
      throw Error('unsupported request');
    } catch (_) { return {captureFailure:true}; }
  };
})();
