// Formulário em formato de chat: grava direto no banco do CRM (Supabase)
const SB_URL = "https://rptcvgwgttqsfkeybmbf.supabase.co";
const SB_KEY = "sb_publishable_6xJqgWL9YGJoE4yiuFSAlQ_oB6xAf--"; // chave pública
const CARGOS = ["Dono / Sócio", "Diretor / Gerente", "Responsável pelo marketing", "Funcionário / Outro"];
const SEGMENTOS = ["Prestador de serviços", "Saúde / Clínica / Estética", "Alimentação / Delivery", "Varejo / Loja", "Automotivo", "Outro"];
const FATURAMENTOS = ["Até R$ 20 mil", "R$ 20 mil a R$ 50 mil", "R$ 50 mil a R$ 100 mil", "R$ 100 mil a R$ 300 mil", "Acima de R$ 300 mil"];
const PERGUNTAS = ["nome", "whatsapp", "cargo", "segmento", "faturamento", "instagram"];
const STORE = "my7_quiz", box = document.getElementById("quiz");
let s, origem, err = "", sending = false, failed = false, queue = Promise.resolve();

const today = () => new Date().toISOString().slice(0, 10);
const first = (n) => n.trim().split(/\s+/)[0] || "";
const segmento = () => (s.seg === "Outro" ? s.segOutro.trim() : s.seg);
const question = (i) => [
  "Oi! 👋 Sou a assistente da MY7. Em menos de 1 minuto eu entendo seu negócio e te mostro como podemos trazer mais clientes. Como posso te chamar?",
  `Prazer, ${first(s.nome)}! Qual é o seu WhatsApp? É por lá que vou te mandar o diagnóstico.`,
  "Show! E qual é o seu cargo na empresa?",
  "Em qual segmento sua empresa atua?",
  "Pra eu indicar a estratégia certa: qual é o faturamento mensal médio da empresa? Fica só entre nós. 🤝",
  "Última! 🏁 Qual é o @ do Instagram da marca? Vou dar uma olhada antes de te chamar.",
][i];
const answer = (i) => [s.nome.trim(), s.whats, s.cargo, segmento(), s.fat, s.insta ? "@" + s.insta : "Não tenho Instagram"][i];
function maskPhone(v) {
  const d = v.replace(/\D/g, "").slice(0, 11);
  if (d.length <= 2) return d.length ? `(${d}` : "";
  if (d.length <= 6) return `(${d.slice(0, 2)}) ${d.slice(2)}`;
  const c = d.length <= 10 ? 6 : 7;
  return `(${d.slice(0, 2)}) ${d.slice(2, c)}-${d.slice(c)}`;
}
function validate() {
  const i = s.step;
  if (i === 0 && s.nome.trim().length < 2) return "Me diz como posso te chamar? 🙂";
  if (i === 1 && !/^\d{10,11}$/.test(s.whats.replace(/\D/g, ""))) return "Hmm, esse número parece incompleto. Confere pra mim? 🙂";
  if ((i === 2 && !s.cargo) || (i === 4 && !s.fat) || (i === 3 && !s.seg)) return "Escolhe uma das opções pra mim? 🙂";
  if (i === 3 && segmento().length < 2) return "Me conta qual é o segmento? 🙂";
  if (i === 5 && !/^[A-Za-z0-9._]{0,60}$/.test(s.insta)) return "Use só letras, números, ponto e _ no @ 🙂";
  return "";
}
function save(etapa, completo) {
  const u = readUtms();
  const body = JSON.stringify({
    p_id: s.id, p_nome: s.nome.trim(), p_whatsapp: "55" + s.whats.replace(/\D/g, ""),
    p_cargo: s.cargo || null, p_segmento: segmento() || null, p_faturamento: s.fat || null, p_instagram: s.insta || null, p_origem: origem,
    p_utm_source: u.utm_source || null, p_utm_medium: u.utm_medium || null, p_utm_campaign: u.utm_campaign || null, p_utm_content: u.utm_content || null, p_utm_term: u.utm_term || null,
    p_ultima_etapa: etapa, p_completo: completo,
  });
  // em fila: um salvamento parcial nunca passa por cima do final
  queue = queue.catch(() => {}).then(async () => {
    const r = await fetch(SB_URL + "/rest/v1/rpc/save_lead_progress", { method: "POST", keepalive: true, headers: { apikey: SB_KEY, "Content-Type": "application/json" }, body });
    if (!r.ok) throw new Error("HTTP " + r.status);
  });
  return queue;
}
const persist = () => { try { localStorage.setItem(STORE, JSON.stringify(s)); } catch {} };
async function advance() {
  if (sending) return;
  const i = s.step;
  err = validate();
  if (err) return draw();
  const extra = i === 2 ? { cargo: s.cargo } : i === 3 ? { segmento: segmento() } : i === 4 ? { faturamento: s.fat } : {};
  track("trackCustom", "QuizEtapa", Object.assign({ etapa: i + 1, pergunta: PERGUNTAS[i], origem }, extra));
  if (i < 5) {
    s.step = i + 1; persist(); draw();
    if (i >= 1) save(i + 1, false).catch((e) => console.error(e));
    if (i === 1) track("trackCustom", "QuizWhatsApp", { origem });
    return;
  }
  sending = true; failed = false; draw();
  try { await save(6, true); }
  catch (e) { console.error(e); sending = false; failed = true; return draw(); }
  const set = (k, v) => sessionStorage.setItem("my7_" + k, v);
  sessionStorage.removeItem("my7_lead_tracked");
  set("lead_id", s.id); set("first_name", first(s.nome)); set("lead_whats", "55" + s.whats.replace(/\D/g, ""));
  set("lead_cargo", s.cargo); set("lead_segmento", segmento()); set("lead_faturamento", s.fat);
  localStorage.removeItem(STORE);
  location.href = "obrigado.html";
}
function el(tag, props, ...kids) { const n = Object.assign(document.createElement(tag), props); n.append(...kids.filter(Boolean)); return n; }
const bot = (t, c) => el("div", { className: "msg bot" + (c ? " " + c : ""), textContent: t });
function close() {
  if (s.step > 0 && !confirm(`Faltam só ${6 - s.step} perguntas! Quer mesmo sair?`)) return;
  track("trackCustom", "QuizAbandonado", { etapa: s.step + 1, pergunta: PERGUNTAS[s.step], origem });
  box.hidden = true; document.body.style.overflow = "";
}
function field(key, props) {
  const i = el("input", Object.assign({ value: s[key], maxLength: 120 }, props));
  i.oninput = () => { if (key === "whats") i.value = maskPhone(i.value); if (key === "insta") i.value = i.value.replace(/^@/, "").trim(); s[key] = i.value; persist(); };
  return i;
}
function draw() {
  const i = s.step, chat = el("div", { className: "chat" });
  for (let k = 0; k < i; k++) chat.append(bot(question(k)), el("div", { className: "msg me", textContent: answer(k) }));
  chat.append(bot(question(i)));
  const opts = i === 2 ? CARGOS : i === 3 ? SEGMENTOS : i === 4 ? FATURAMENTOS : null, key = i === 2 ? "cargo" : i === 3 ? "seg" : "fat";
  if (opts) opts.forEach((o) => chat.append(el("button", { type: "button", className: "opt" + (s[key] === o ? " on" : ""), textContent: o, onclick: () => { s[key] = o; err = ""; persist(); if (i === 3 && o === "Outro") draw(); else advance(); } })));
  if (err) chat.append(bot(err, "bad"));
  if (failed) chat.append(bot("Ops, não consegui enviar agora. Tenta de novo ou me chama no WhatsApp. 🙂", "bad"), el("a", { className: "opt", href: "https://wa.me/5544991731086", target: "_blank", rel: "noopener", textContent: "Falar no WhatsApp" }));
  let form = null, input = null;
  if (!opts || (i === 3 && s.seg === "Outro")) {
    if (i === 0) input = field("nome", { placeholder: "Seu nome", autocomplete: "given-name" });
    if (i === 1) input = field("whats", { placeholder: "(00) 00000-0000", type: "tel", autocomplete: "tel" });
    if (i === 3) input = field("segOutro", { placeholder: "Qual segmento?" });
    if (i === 5) input = field("insta", { placeholder: "@suamarca" });
    form = el("form", { onsubmit: (e) => { e.preventDefault(); advance(); } }, el("div", { className: "send" }, input, el("button", { className: "btn", disabled: sending, textContent: sending ? "..." : "→" })),
      i === 1 ? el("small", { textContent: "🔒 Sem spam. Só nosso time vai falar com você." }) : null,
      i === 5 ? el("button", { type: "button", className: "opt", disabled: sending, textContent: "Não tenho Instagram", onclick: () => { s.insta = ""; advance(); } }) : null);
  }
  const prog = el("div", { className: "prog" }, el("i", {})); prog.firstChild.style.width = (i / 6) * 100 + "%";
  const top = el("div", { className: "qtop" },
    el("button", { type: "button", textContent: "←", ariaLabel: "Voltar", disabled: i === 0, onclick: () => { err = ""; failed = false; s.step--; persist(); draw(); } }),
    el("div", {}, el("b", { textContent: "Assistente MY7" }), el("small", { textContent: `Pergunta ${i + 1} de 6` })),
    el("button", { type: "button", textContent: "×", ariaLabel: "Fechar", onclick: close }));
  box.replaceChildren(el("div", { className: "panel", role: "dialog", ariaModal: "true" }, prog, top, chat, form));
  chat.scrollTop = chat.scrollHeight;
  if (input) input.focus();
}
function open(o) {
  origem = o; err = ""; failed = false; sending = false;
  s = { id: crypto.randomUUID(), day: today(), step: 0, nome: "", whats: "", cargo: "", seg: "", segOutro: "", fat: "", insta: "" };
  try { const v = JSON.parse(localStorage.getItem(STORE)); if (v && v.day === today() && v.step > 0 && v.step < 6 && v.id) s = v; } catch {}
  box.hidden = false; document.body.style.overflow = "hidden";
  track("trackCustom", "QuizIniciado", { origem });
  draw();
}
document.querySelectorAll("[data-quiz]").forEach((b) => (b.onclick = () => open(b.dataset.quiz)));
addEventListener("keydown", (e) => { if (e.key === "Escape" && !box.hidden) close(); });
const menu = document.getElementById("menu"), nav = document.querySelector("header nav");
menu.onclick = () => menu.setAttribute("aria-expanded", nav.classList.toggle("open"));
nav.onclick = () => nav.classList.remove("open");
if (location.hash === "#quiz") open("hero");
