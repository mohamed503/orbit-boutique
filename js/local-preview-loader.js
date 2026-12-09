/* Orbit Boutique — Lazy Loader for Local Preview Fallback Scripts (v8.3.0-P1) */
(function(g){'use strict';
const S=['js/variants-admin-ui.js?v=8.3.0','js/orders-returns-engine.js?v=8.3.0'];
let p=null;
function loadOne(src){
  return new Promise((res,rej)=>{
    const ex=document.querySelector('script[data-orbit-local="'+src+'"]');
    if(ex){if(ex.dataset.loaded==='1')return res();ex.addEventListener('load',res,{once:true});ex.addEventListener('error',()=>rej(new Error('Load failed: '+src)),{once:true});return;}
    const el=document.createElement('script');
    el.src=src;el.async=false;el.dataset.orbitLocal=src;
    el.addEventListener('load',()=>{el.dataset.loaded='1';res();},{once:true});
    el.addEventListener('error',()=>rej(new Error('Load failed: '+src)),{once:true});
    (document.body||document.head).appendChild(el);
  });
}
function ensureLoaded(){
  const sb=g.OrbitSupabaseClient;
  if(sb&&typeof sb.isConfigured==='function'&&sb.isConfigured())return Promise.resolve(false);
  if(g.OrbitVariantsAdminUI&&g.OrbitOrdersReturnsEngine)return Promise.resolve(true);
  if(!p)p=S.reduce((c,s)=>c.then(()=>loadOne(s)),Promise.resolve()).then(()=>true).catch((e)=>{p=null;throw e;});
  return p;
}
g.OrbitLocalPreviewLoader=Object.freeze({ensureLoaded});
})(typeof window!=='undefined'?window:globalThis);
