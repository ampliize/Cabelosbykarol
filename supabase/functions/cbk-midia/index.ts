// cbk-midia — guarda no Storage (bucket privado "midias") as fotos, áudios, figurinhas, vídeos e
// documentos que a cliente manda, para a equipe ver, ouvir e baixar pelo CRM.
// Chamada pelo n8n (CBK · WA Entrada) com { mensagem_id, base64, mimetype, nome } e, uma vez por dia,
// pelo pg_cron com { acao: "limpar" } para apagar o que passou do prazo (midias_dias_guardar).
// Autenticação: header x-cbk-secret (mesmo segredo do Vault).
import { createClient } from "npm:@supabase/supabase-js@2";

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });

const EXT: Record<string, string> = {
  "image/jpeg": "jpg", "image/png": "png", "image/webp": "webp", "image/gif": "gif",
  "audio/ogg": "ogg", "audio/mpeg": "mp3", "audio/mp4": "m4a", "audio/aac": "aac",
  "video/mp4": "mp4", "video/3gpp": "3gp", "video/quicktime": "mov",
  "application/pdf": "pdf",
};

function extensao(mime: string, nome?: string): string {
  const base = mime.split(";")[0].trim().toLowerCase();
  if (EXT[base]) return EXT[base];
  const m = (nome ?? "").match(/\.([a-z0-9]{1,6})$/i);
  if (m) return m[1].toLowerCase();
  return base.split("/")[1]?.replace(/[^a-z0-9]/g, "").slice(0, 6) || "bin";
}

function decodificar(b64: string): Uint8Array {
  const limpo = b64.includes(",") && b64.startsWith("data:") ? b64.slice(b64.indexOf(",") + 1) : b64;
  const bin = atob(limpo.replace(/\s/g, ""));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ erro: "use POST" }, 405);
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false },
  });
  const { data: autorizado } = await db.rpc("checar_segredo_interno", { p_segredo: req.headers.get("x-cbk-secret") ?? "" });
  if (!autorizado) return json({ erro: "não autorizado" }, 401);

  let body: Record<string, unknown> = {};
  try { body = await req.json(); } catch { return json({ erro: "corpo inválido" }, 400); }

  // limpeza diária
  if (body.acao === "limpar") {
    let apagados = 0;
    for (let rodada = 0; rodada < 20; rodada++) {
      const { data: vencidos, error } = await db.rpc("midias_vencidas", { p_limite: 500 });
      if (error) return json({ ok: false, erro: error.message }, 500);
      if (!vencidos?.length) break;
      const paths = vencidos.map((v: { media_path: string }) => v.media_path);
      const { error: e2 } = await db.storage.from("midias").remove(paths);
      if (e2) return json({ ok: false, erro: e2.message, apagados }, 500);
      await db.rpc("midias_marcar_apagadas", { p_ids: vencidos.map((v: { mensagem_id: number }) => v.mensagem_id) });
      apagados += paths.length;
    }
    return json({ ok: true, apagados });
  }

  const mensagemId = Number(body.mensagem_id);
  const base64 = String(body.base64 ?? "");
  if (!mensagemId || !base64) return json({ ok: false, erro: "mensagem_id e base64 são obrigatórios" }, 400);

  const { data: destino } = await db.rpc("midia_destino", { p_mensagem_id: mensagemId });
  if (!destino?.conversa_id) return json({ ok: false, erro: "mensagem não encontrada" }, 404);

  const mime = String(body.mimetype || "application/octet-stream").split(";")[0].trim();
  let bytes: Uint8Array;
  try { bytes = decodificar(base64); } catch { return json({ ok: false, erro: "base64 inválido" }, 400); }
  if (!bytes.length) return json({ ok: false, erro: "arquivo vazio" }, 400);

  const path = `${destino.conversa_id}/${mensagemId}.${extensao(mime, String(body.nome ?? destino.texto ?? ""))}`;
  const { error: eUp } = await db.storage.from("midias").upload(path, bytes, { contentType: mime, upsert: true });
  if (eUp) return json({ ok: false, erro: eUp.message }, 500);

  const { error: eReg } = await db.rpc("registrar_midia", {
    p_mensagem_id: mensagemId, p_path: path, p_mime: mime, p_bytes: bytes.length,
  });
  if (eReg) return json({ ok: false, erro: eReg.message }, 500);
  return json({ ok: true, path, bytes: bytes.length });
});
