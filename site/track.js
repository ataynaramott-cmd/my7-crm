// Pixel da Meta e UTMs
const PIXEL_ID = "369938764822619";
!function(f,b,e,v,n,t,s){if(f.fbq)return;n=f.fbq=function(){n.callMethod?n.callMethod.apply(n,arguments):n.queue.push(arguments)};if(!f._fbq)f._fbq=n;n.push=n;n.loaded=!0;n.version='2.0';n.queue=[];t=b.createElement(e);t.async=!0;t.src=v;s=b.getElementsByTagName(e)[0];s.parentNode.insertBefore(t,s)}(window,document,'script','https://connect.facebook.net/en_US/fbevents.js');
fbq("init", PIXEL_ID); fbq("track", "PageView");
const UTM_KEYS = ["utm_source", "utm_medium", "utm_campaign", "utm_content", "utm_term"];
(function () {
  const p = new URLSearchParams(location.search), found = {};
  UTM_KEYS.forEach((k) => { const v = p.get(k); if (v) found[k] = v.slice(0, 120); });
  if (Object.keys(found).length) sessionStorage.setItem("my7_utms", JSON.stringify(found));
})();
function readUtms() { try { return JSON.parse(sessionStorage.getItem("my7_utms") || "{}"); } catch { return {}; } }
function track(kind, event, params, eventID) {
  const p = Object.assign({}, readUtms(), params);
  try { eventID ? fbq(kind, event, p, { eventID }) : fbq(kind, event, p); } catch {}
}
