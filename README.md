# MY7. CRM

CRM de leads da MY7, feito pelo Claude. Ele lê o mesmo banco do quiz do site (Supabase próprio, projeto my7-crm):
login individual de cada pessoa, login mestre (admin), score A/B/C/D, cadência de 5 dias,
lista fria automática, alertas em tempo real e avatar personalizado.

Site estático (HTML + JS), sem build. Basta servir a pasta.

## Banco de dados
Supabase `my7-crm` (sa-east-1). Rode `sql/001` → `002` → `003` → `004` → `005` → `006` em um projeto novo para recriar tudo.
O quiz do site (Lovable) usa a função `save_lead_progress` (003); para ele gravar aqui, aponte o site para este projeto.
