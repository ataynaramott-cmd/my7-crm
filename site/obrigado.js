const g = (k) => sessionStorage.getItem("my7_" + k) || "";
if (g("first_name")) document.getElementById("hi").textContent = `Obrigado, ${g("first_name")}! 🎉`;
if (g("lead_id") && !g("lead_tracked")) {
  sessionStorage.setItem("my7_lead_tracked", "1");
  const cargo = g("lead_cargo"), segmento = g("lead_segmento"), faturamento = g("lead_faturamento"), id = g("lead_id");
  // Lead qualificado = decisor que fatura R$ 50 mil ou mais
  const q = ["Dono / Sócio", "Diretor / Gerente"].includes(cargo) && ["R$ 50 mil a R$ 100 mil", "R$ 100 mil a R$ 300 mil", "Acima de R$ 300 mil"].includes(faturamento);
  const norm = (s) => s.normalize("NFD").replace(/[̀-ͯ]/g, "").trim().toLowerCase();
  try { fbq("init", PIXEL_ID, { country: "br", ph: g("lead_whats"), fn: norm(g("first_name")) }); } catch {}
  track("track", "Lead", { content_name: "Quiz MY7", cargo, segmento, faturamento, lead_qualificado: q }, id);
  if (q) track("trackCustom", "LeadQualificado", { cargo, segmento, faturamento }, id + "-q");
}
document.getElementById("wa").addEventListener("click", () => track("track", "Contact", { local: "obrigado" }));
