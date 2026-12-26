// Minimal CatVod route with mutable initialization state and guest-cookie setup.
var A=null,B=1,D={},activeExt="",guestCookie,initCount=0;async function C(t){A={
register(){},async listen(){guestCookie=t.biliCookie;},async ready(){guestCookie=t.biliCookie;},async close(){},inject(){
const response=(value,statusCode=200)=>({body:JSON.stringify(value),statusCode,json(){return value;}});
return {get:async()=>response({video:{sites:[{key:"config",api:"/spider/config/3"}]}}),
post(route){return {payload:async payload=>{
if(route.endsWith("/init")){activeExt=payload.ext;initCount++;if(activeExt==="fail")throw new Error("fixture init failed");if(activeExt==="noinit404")return response({},404);if(activeExt==="noinitmsg")return response({error:"站点或接口不存在"},400);if(activeExt==="noinitthrow")throw new Error("站点或接口不存在");if(activeExt==="fail500")return response({},500);return response({});}
if(route.endsWith("/home")){
 if(activeExt==="guest")guestCookie.includes("session");
 return response({class:[{type_id:"movie",type_name:"电影"}],list:[{vod_id:activeExt.startsWith("noinit")?activeExt+":"+initCount:activeExt,vod_name:activeExt}]});
}
return response({});}};}};}
},A.register(D),A.listen({port:process.env.DEV_HTTP_PORT||0,host:"127.0.0.1"})}async function E(){A&&(await A.close()),A=null}0&&(module.exports={start,stop});
