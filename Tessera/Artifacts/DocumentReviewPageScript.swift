import Foundation

/// Executed only after the native main-frame/origin check, in a dedicated
/// WKContentWorld. The realm receives page-owned pins, never native review state.
enum DocumentReviewPageScript {
    // Shared verbatim with the deterministic JavaScriptCore regression test.
    static let groupPins = #"""
    positions => {
      const sorted=positions.map((pin,index)=>({...pin,index})).sort((a,b)=>a.y-b.y||a.index-b.index),groups=[];
      let previousY=-Infinity;
      for(const pin of sorted){
        let group=groups[groups.length-1];
        if(!group||pin.y-previousY>=1){group={x:pin.x,y:pin.y,members:[]};groups.push(group);}
        group.members.push(pin);previousY=pin.y;
      }
      return groups.map(group=>{
        group.members.sort((a,b)=>a.token-b.token);
        return {token:group.members[0].token,tokens:group.members.map(pin=>pin.token),ys:group.members.map(pin=>pin.y),x:group.x,y:group.y};
      });
    }
    """#
    static let source = #"""
    (() => {
      if (window !== window.top || globalThis.tesseraDocumentReview) return;
      const encoder = new TextEncoder();
      const utf8 = s => encoder.encode(s).length;
      const bytes = s => { const a=encoder.encode(s); let b=''; for(let i=0;i<a.length;i+=8192)b+=String.fromCharCode(...a.subarray(i,i+8192));return btoa(b); };
      const norm = s => s.replace(/[\t\r\n ]+/g,' ').replace(/^ | $/g,'');
      let marking=false, outline=null, outlinedTarget=null, outlineObserver=null, outlineFrame=0, layers=[], gutter=null, gutterWidth=0;
      let pinInput=null, pinFrame=0, pinTargets=[], pinLayout='', unresolvedQuotes=false, resolveFailed=false;
      let resolveTimer=0, resolveDeadline=0, attributeTimer=0, attributeSince=0, attributeDelay=500, observingAll=null;
      // A retry is due while a quote is hidden or the last resolution failed.
      const retryPending = () => unresolvedQuotes||resolveFailed;
      let pinTextNodes=new WeakSet();
      const cancelPinResolution = () => {clearTimeout(resolveTimer);resolveTimer=0;clearTimeout(attributeTimer);attributeTimer=0;attributeSince=0;};
      const schedulePinResolution = (delay=500) => {
        const deadline=performance.now()+delay;
        if(resolveTimer&&resolveDeadline<=deadline)return;
        clearTimeout(resolveTimer);resolveDeadline=deadline;
        // Keep document scans off the geometry frame and give live edits a bounded retry.
        resolveTimer=setTimeout(()=>{
          resolveTimer=0;
          try{resolvePins();}catch{resolveFailed=true;observePage();return;}
          schedulePins();
        },delay);
      };
      // Attribute writes retry once they settle (an animation can write every
      // frame), and at least every 8 s while they continue. Each such retry that
      // leaves a quote hidden doubles the wait; page changes, success and reader
      // input reset it.
      const scheduleAttributeRetry = () => {
        const now=performance.now();
        if(!attributeSince)attributeSince=now;
        clearTimeout(attributeTimer);
        attributeTimer=setTimeout(()=>{attributeTimer=0;attributeSince=0;attributeDelay=Math.min(attributeDelay*2,8000);schedulePinResolution(0);},
        Math.max(0,Math.min(attributeDelay,attributeSince+8000-now)));
      };
      const measurePins = () => {
        unresolvedQuotes=false;
        const measured=pinTargets.map(entry=>{
          const {pin,target}=entry;
          let rects=[];
          if(target instanceof Range){
            const a=target.startContainer.parentElement,b=target.endContainer.parentElement;
            if(!target.collapsed&&textOwnerVisible(a)&&(a===b||textOwnerVisible(b)))rects=[...target.getClientRects()];
          }else if(target?.isConnected)rects=[target.getBoundingClientRect()];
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
      };
      const pinLayoutKey = measured => JSON.stringify(measured.map(({rects})=>rects.map(r=>[r.x+scrollX,r.y+scrollY,r.width,r.height])));
      const schedulePins = () => {
        if(pinInput?.pins.length&&!pinFrame)pinFrame=requestAnimationFrame(()=>{
          pinFrame=0;
          const measured=measurePins();
          if(pinLayoutKey(measured)!==pinLayout)drawPins(measured);
        });
      };
      const pinObserver=new ResizeObserver(schedulePins);
      const overlayNode = node => node.nodeType===1 && node.closest('[data-tessera-review-overlay]');
      const projectionAttributes=['id','hidden','inert','contenteditable'];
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
      const observePage = () => {
        const all=retryPending();
        if(!pinInput?.pins.length||observingAll===all)return;
        observingAll=all;
        pinChanges.observe(document.documentElement,{subtree:true,childList:true,characterData:true,attributes:true,
          ...(all?{}:{attributeFilter:watchedAttributes})});
      };
      const watchPins = () => {
        pinObserver.disconnect();pinChanges.disconnect();observingAll=null;pinTextNodes=new WeakSet();
        if(!pinInput?.pins.length)return;
        const owners=new Set([document.documentElement,document.body]);
        for(const {target} of pinTargets){
          if(target instanceof Range){
            for(const node of [target.startContainer,target.endContainer]){
              pinTextNodes.add(node);
              if(node.parentElement)owners.add(node.parentElement);
            }
          }else if(target)owners.add(target);
        }
        owners.forEach(e=>pinObserver.observe(e));
        observingAll=null;observePage();
      };
      window.addEventListener('resize',schedulePins);
      // A CSS transition can finish revealing a quote without another mutation.
      ['transitionend','animationend'].forEach(t=>document.addEventListener(t,()=>{if(retryPending())scheduleAttributeRetry();},{capture:true,passive:true}));
      // A reader's tap or key may reveal a hidden quote: a pending retry comes promptly.
      ['pointerdown','keydown'].forEach(t=>document.addEventListener(t,()=>{
        attributeDelay=500;
        if(attributeTimer){clearTimeout(attributeTimer);attributeTimer=0;attributeSince=0;scheduleAttributeRetry();}
      },{capture:true,passive:true}));
      window.addEventListener('scroll',schedulePins,{capture:true,passive:true});
      const groupPins = \#(groupPins);
      const reserveGutter = width => {
        if(!document.body||width===gutterWidth)return;
        if(gutter)gutter.remove();
        gutter=document.createElement('style');gutter.setAttribute('data-tessera-review-overlay','');
        const padding=parseFloat(getComputedStyle(document.body).paddingLeft)||0;
        gutter.textContent='body { padding-left: '+(padding+width)+'px !important; box-sizing: border-box; }';
        document.head.appendChild(gutter);gutterWidth=width;scheduleOutline();
      };
      const excluded = e => {
        for(let p=e;p;p=p.parentElement){
          if(p.matches('script,style,noscript,input,textarea,select,[hidden],[inert],[data-tessera-review-overlay]'))return true;
          const c=getComputedStyle(p);if(c.display==='none'||c.visibility==='hidden'||c.visibility==='collapse'||c.contentVisibility==='hidden')return true;
        }return false;
      };
      const textOwnerVisible = e => e&&!e.isContentEditable&&document.designMode!=='on'&&!excluded(e);
      const textVisible = n => {
        if(!n.length||!textOwnerVisible(n.parentElement))return false;
        const range=document.createRange();range.selectNodeContents(n);return range.getClientRects().length>0;
      };
      const visibleWords = e => {
        const walker=document.createTreeWalker(e,NodeFilter.SHOW_TEXT);let text='';
        for(let n;(n=walker.nextNode());)if(textVisible(n))text+=n.data;
        return norm(text);
      };
      const reviewableBox = e => {
        if (!e || !e.isConnected || !e.getClientRects().length) return false;
        const r = e.getBoundingClientRect();
        return Number.isFinite(r.width) && Number.isFinite(r.height) && r.width > 0 && r.height > 0;
      };
      const eligible = e => {
        if(!(e instanceof Element)||e.closest('iframe,[data-tessera-review-overlay]'))return null;
        const chart=e.closest('svg,canvas'),table=e.closest('table');
        const candidate=chart || (table&&!e.closest('button,a,input,textarea,select') ? table :
          e.closest('img,pre,button,a,input,textarea,select,svg,canvas,table'));
        return reviewableBox(candidate) ? candidate : null;
      };
      // Keep the first observed owner of each ordinary CSS path. Only a later
      // occupant needs a token to distinguish it from pins for the first owner.
      const firstOwners=new Map(), nodeIDs=new WeakMap();
      let nextNodeID=0, observedNodes=new Map();
      function bindLocator(el,path,nodes) {
        if(utf8(path)>2048)throw Error('locator limit');
        if(!path.includes(':nth-of-type('))return path;
        if(!firstOwners.has(path)&&firstOwners.size<1024)firstOwners.set(path,new WeakRef(el));
        let key=path;
        if(firstOwners.get(path)?.deref()!==el){
          if(!nodeIDs.has(el))nodeIDs.set(el,++nextNodeID);
          key=path+'/*'+nodeIDs.get(el)+'*/';
          if(utf8(key)>2048){
            // The second binding cannot fit; a bare locator must no longer resolve.
            if(firstOwners.has(path))firstOwners.set(path,null);
            return path;
          }
        }
        const id=nodeIDs.get(el);
        if(id&&!nodes.has(id)){
          if(nodes.size>=1024){
            for(const [k,ref] of nodes)if(ref.deref()?.getRootNode()!==document)nodes.delete(k);
            if(nodes.size>=1024)throw Error('element limit');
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
      const path = (el,nodes) => {
        const target=el;
        const parts=[];let depth=0;
        while(el&&el.nodeType===1){
          if(++depth>64)throw Error('locator limit');
          const tag=el.tagName.toLowerCase();
          if(el.id){const id=CSS.escape(el.id);if(document.querySelectorAll('#'+id).length===1){parts.unshift(tag+'#'+id);break;}}
          let n=1;for(let p=el.previousElementSibling;p;p=p.previousElementSibling)if(p.tagName===el.tagName)n++;
          parts.unshift(tag+':nth-of-type('+n+')');el=el.parentElement;
        }
        return bindLocator(target,parts.join(' > '),nodes);
      };
      const element = (el,nodes=observedNodes) => {
        if(!reviewableBox(el))throw Error('element unavailable');
        const r=el.getBoundingClientRect(), e={locator:path(el,nodes),tag:el.tagName.toLowerCase(),box:{x:r.x+scrollX,y:r.y+scrollY,width:r.width,height:r.height,unit:'css_px'}};
        if(el.hasAttribute('alt'))e.alt=el.getAttribute('alt');
        if(el.hasAttribute('src'))e.src=el.getAttribute('src');
        const label=el.getAttribute('aria-label');
        // Never inspect a form value or the text children of a form control.
        // Case-blind: an XHTML document reports lowercase tag names.
        if(!/^(input|textarea|select)$/i.test(el.tagName)){
          const excerpt=label||visibleWords(el);if(excerpt)e.excerpt=excerpt;
        }
        else {
          // A control is named by its label's own words (never the value, nor
          // another control's), then its placeholder: "Name", not "input".
          const name=label||[...(el.labels||[])].map(visibleWords).filter(Boolean).join(' ')||el.getAttribute('placeholder')||el.getAttribute('title');
          if(name)e.excerpt=name;
        }
        if(utf8(e.alt||'')>2048)delete e.alt;
        if(utf8(e.src||'')>4096)delete e.src;
        if(utf8(e.excerpt||'')>2048)e.excerpt=capped(e.excerpt,2048);
        return e;
      };
      // The longest prefix within n UTF-8 bytes, whole characters only.
      const capped=(t,n)=>{let o='',b=0;for(const ch of t){const k=utf8(ch);if(b+k>n)break;o+=ch;b+=k;}return o;};
      const projection = () => {
        const blocks=[], leaves=[];let total=0,last=null;
        const walker=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT);
        for(let n;(n=walker.nextNode());){
          if(!textVisible(n))continue;
          const parent=n.parentElement;
          const owner=parent.closest('p,h1,h2,h3,h4,h5,h6,li,td,th,pre,blockquote,div,section,main,body')||parent;
          if(!last||last.owner!==owner){last={owner,id:'p'+blocks.length,text:'',nodes:[]};blocks.push(last);}
          const start=last.text.length;last.text+=n.data;last.nodes.push({node:n,start});leaves.push({node:n,block:last,start});
          total+=utf8(n.data);if(total>262144||blocks.length>1024)throw Error('projection limit');
        }
        return {blocks:blocks.map(b=>({id:b.id,text:{bytes:bytes(b.text)}})),leaves,groups:blocks};
      };
      const normalized = p => {
        let stream='',data=[],starts=[],ends=[];
        for(const block of p.groups){
          let chars='',bs=[],ss=[],es=[],pending=null;
          for(const leaf of block.nodes){
            let offset=0;
            for(const ch of leaf.node.data){
              const end=offset+ch.length;
              if(/[\t\r\n ]/.test(ch)){
                if(bs.length)pending={start:pending?pending.start:{node:leaf.node,offset},end:{node:leaf.node,offset:end}};
              }else{
                if(pending){chars+=' ';bs.push(32);ss.push(pending.start);es.push(pending.end);pending=null;}
                const encoded=encoder.encode(ch),startPoint={node:leaf.node,offset},endPoint={node:leaf.node,offset:end};
                chars+=ch;for(const byte of encoded){bs.push(byte);ss.push(startPoint);es.push(endPoint);}
              }offset=end;
            }
          }
          if(!bs.length)continue;
          if(data.length){stream+=' ';data.push(32);starts.push(ends[ends.length-1]);ends.push(ss[0]);}
          stream+=chars;for(let i=0;i<bs.length;i++){data.push(bs[i]);starts.push(ss[i]);ends.push(es[i]);}
        }return {stream,data,starts,ends};
      };
      const nearest = (haystack,needle,position) => {
        if(!needle.length)return -1;const failure=new Array(needle.length).fill(0);
        for(let i=1,j=0;i<needle.length;i++){while(j&&needle[i]!==needle[j])j=failure[j-1];if(needle[i]===needle[j])j++;failure[i]=j;}
        let best=-1,distance=Infinity;
        for(let i=0,j=0;i<haystack.length;i++){while(j&&haystack[i]!==needle[j])j=failure[j-1];if(haystack[i]===needle[j])j++;if(j===needle.length){const at=i-j+1,d=Math.abs(at-position);if(d<distance){best=at;distance=d;}j=failure[j-1];}}
        return best;
      };
      const selection = requestID => {
        // Text selected inside an iframe belongs to that frame's document:
        // this one has no selection, and its focus sits on the frame element.
        const s=getSelection();if(!s||s.isCollapsed||!s.rangeCount){const a=document.activeElement;throw Error(a&&/^i?frame$/i.test(a.tagName)?'selection in frame':'no selection');}
        const r=s.getRangeAt(0).cloneRange();const p=projection();let first=null,last=null;
        for(const leaf of p.leaves){
          const n=leaf.node;if(r.comparePoint(n,n.length)<0||r.comparePoint(n,0)>0)continue;
          const a=r.startContainer===n?r.startOffset:0,b=r.endContainer===n?r.endOffset:n.length;if(b<=a)continue;
          const point=x=>({blockID:leaf.block.id,offset:utf8(leaf.block.text.substring(0,leaf.start+x))});
          if(!first)first=point(a);last=point(b);
        }
        if(!first||!last)throw Error('selection outside document');
        const a=p.blocks.findIndex(b=>b.id===first.blockID),b=p.blocks.findIndex(b=>b.id===last.blockID),parts=[];
        for(let i=a;i<=b;i++){const data=Uint8Array.from(atob(p.blocks[i].text.bytes),c=>c.charCodeAt(0));parts.push(new TextDecoder('utf-8',{fatal:true}).decode(data.subarray(i===a?first.offset:0,i===b?last.offset:data.length)));}
        const quote=norm(parts.join(' '));if(!quote)throw Error('no selection');if(utf8(quote)>16384)throw Error('selection limit');
        return {version:1,type:'selection',requestID,blocks:p.blocks,selection:{start:first,end:last},quote};
      };
      let theme={highlight:'rgba(255,175,55,.15)',border:'rgba(180,150,90,.6)',outline:'#aaa'};
      const clear = () => {layers.forEach(e=>e.remove());layers=[];};
      const draw = r => {
        const e=document.createElement('div');e.setAttribute('data-tessera-review-overlay','');
        Object.assign(e.style,{position:'absolute',left:(r.x+scrollX)+'px',top:(r.y+scrollY)+'px',width:r.width+'px',height:r.height+'px',pointerEvents:'none',background:theme.highlight,border:'1px solid '+theme.border,borderRadius:'3px',zIndex:'2147483646',boxSizing:'border-box'});

        document.documentElement.appendChild(e);layers.push(e);
      };
      const measureOutline = () => {
        outlineFrame=0;
        if(!outline||!outlinedTarget)return;
        if(!reviewableBox(outlinedTarget)){showOutline(null);return;}
        const r=outlinedTarget.getBoundingClientRect();
        Object.assign(outline.style,{left:(r.x+scrollX)+'px',top:(r.y+scrollY)+'px',width:r.width+'px',height:r.height+'px'});
      };
      const scheduleOutline = () => {if(outline&&!outlineFrame)outlineFrame=requestAnimationFrame(measureOutline);};
      const showOutline = el => {
        if(el&&el===outlinedTarget){scheduleOutline();return;}
        if(outlineFrame)cancelAnimationFrame(outlineFrame);outlineFrame=0;
        if(outlineObserver)outlineObserver.disconnect();outlineObserver=null;
        window.removeEventListener('resize',scheduleOutline);window.removeEventListener('scroll',scheduleOutline,true);
        if(outline)outline.remove();outline=null;outlinedTarget=el;
        if(!el)return;
        outline=document.createElement('div');outline.setAttribute('data-tessera-review-overlay','');
        Object.assign(outline.style,{position:'absolute',border:'2px solid '+theme.outline,borderRadius:'6px',pointerEvents:'none',zIndex:'2147483647',boxSizing:'border-box'});
        document.documentElement.appendChild(outline);measureOutline();
        outlineObserver=new ResizeObserver(scheduleOutline);outlineObserver.observe(el);outlineObserver.observe(document.documentElement);
        window.addEventListener('resize',scheduleOutline);window.addEventListener('scroll',scheduleOutline,{capture:true,passive:true});
      };
      const resolvePins = () => {
        let n=null;
        pinTargets=pinInput.pins.map(pin=>{
          let target;
          if(pin.locator){try{target=observedTarget(pin.locator);}catch{throw Error('invalid locator');}}
          else if(pin.quote){
            n=n||normalized(projection());
            const quote=Uint8Array.from(atob(pin.quote.bytes),c=>c.charCodeAt(0)),at=nearest(n.data,quote,pin.position);
            const start=n.starts[at],end=n.ends[at+quote.length-1];
            if(start&&end){target=document.createRange();target.setStart(start.node,start.offset);target.setEnd(end.node,end.offset);}
          }
          return {pin,target};
        });
        resolveFailed=false;
        // Known before the next frame measures, so the observer keeps watching for a reveal.
        unresolvedQuotes=pinTargets.some(e=>e.pin.quote&&!e.target);watchPins();
      };
      const drawPins = measured => {
        clear();const positions=[];
        for(const {pin,rects} of measured){
          rects.forEach(r=>draw(r));
          if(rects.length){const r=rects[0];positions.push({token:pin.token,x:r.x+scrollX,y:r.y+scrollY});}
        }
        pinLayout=pinLayoutKey(measured);
        return groupPins(positions);
      };
      const suppress = e => {if(marking&&eligible(e.target)){e.preventDefault();e.stopImmediatePropagation();}};
      ['pointerdown','pointerup','mousedown','mouseup','touchstart','touchend','click','dblclick','contextmenu','beforeinput','keydown'].forEach(t=>document.addEventListener(t,suppress,{capture:true,passive:false}));
      document.addEventListener('pointermove',e=>{if(marking)showOutline(eligible(e.target));},true);
      globalThis.tesseraDocumentReview = Object.freeze({
        setTheme(next){
          theme=next;
          layers.forEach(e=>{e.style.background=theme.highlight;e.style.borderColor=theme.border;});
          if(outline)outline.style.borderColor=theme.outline;
        },
        setMark(on){marking=!!on;if(!marking)showOutline(null);},
        selection,
        selectionBounds(x,y,anchor){
          let r=null;
          if(anchor){
            if(anchor.locator){try{r=observedTarget(anchor.locator)?.getBoundingClientRect();}catch{}}
            else if(anchor.quote){
              const n=normalized(projection()),quote=Uint8Array.from(atob(anchor.quote),c=>c.charCodeAt(0)),at=nearest(n.data,quote,anchor.position);
              if(at>=0){const a=n.starts[at],b=n.ends[at+quote.length-1];if(a&&b){const range=document.createRange();range.setStart(a.node,a.offset);range.setEnd(b.node,b.offset);r=range.getBoundingClientRect();}}
            }
          } else if(x!=null&&y!=null){const el=eligible(document.elementFromPoint(x,y));if(el)r=el.getBoundingClientRect();}
          else {const s=getSelection();if(s&&s.rangeCount)r=s.getRangeAt(0).getBoundingClientRect();}
          if(!r)return null;
          return {x:r.x+scrollX,y:r.y+scrollY,width:r.width,height:r.height};
        },
        preview(x,y){showOutline(eligible(document.elementFromPoint(x,y)));},
        element(requestID,x,y){const el=eligible(document.elementFromPoint(x,y));showOutline(el);if(!el)return {version:1,type:'noTarget',requestID};return {version:1,type:'element',requestID,element:element(el)};},
        snapshot(){const p=projection();const seen=new Set(),elements=[],nodes=new Map();for(const candidate of document.querySelectorAll('img,table,pre,button,a,input,textarea,select,svg,canvas')){const el=eligible(candidate);if(!el||seen.has(el)||!el.getClientRects().length)continue;seen.add(el);elements.push(element(el,nodes));if(elements.length>1024)throw Error('element limit');}observedNodes=nodes;return {blocks:p.blocks,elements};},
        pins(input){
          pinInput=input;cancelPinResolution();
          // Native buttons remain measured in points while the page zooms.
          reserveGutter((input.gutterPoints||44)/(input.zoomScale||1));
          // Highlights from the previous list must not outlive it.
          try{resolvePins();}catch(error){pinTargets=[];unresolvedQuotes=false;resolveFailed=true;watchPins();drawPins([]);throw error;}
          return drawPins(measurePins());
        },
        scroll(locator,position){if(locator){try{observedTarget(locator)?.scrollIntoView({block:'center'});}catch{}}else{const p=projection();let offset=0;for(const b of p.blocks){const text=norm(new TextDecoder().decode(Uint8Array.from(atob(b.text.bytes),c=>c.charCodeAt(0))));if(offset+utf8(text)>=position){p.leaves.find(l=>l.block.id===b.id)?.node.parentElement.scrollIntoView({block:'center'});break;}offset+=utf8(text)+(text?1:0);}}},
        disable(){marking=false;showOutline(null);pinInput=null;pinTargets=[];unresolvedQuotes=false;resolveFailed=false;attributeDelay=500;cancelPinResolution();watchPins();if(pinFrame)cancelAnimationFrame(pinFrame);pinFrame=0;clear();if(gutter){gutter.remove();gutter=null;gutterWidth=0;}}
      });
    })();
    """#
}
