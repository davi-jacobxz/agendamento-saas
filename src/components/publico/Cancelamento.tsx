import { useState } from "react";
import { cancelarMarcacao } from "../../lib/publicApi";

export default function Cancelamento({ token }: { token: string }) {
  const [estado, setEstado] = useState<"confirmar" | "a_cancelar" | "resultado">("confirmar");
  const [mensagem, setMensagem] = useState("");
  async function cancelar() {
    setEstado("a_cancelar");
    try {
      const r = await cancelarMarcacao(token);
      setMensagem(r.mensagem);
    } catch {
      setMensagem("Não foi possível processar o pedido. Tente novamente mais tarde.");
    }
    setEstado("resultado");
  }
  return (
    <main className="mx-auto flex min-h-screen max-w-md flex-col justify-center px-5">
      <section className="cartao">
        <p className="text-xs font-bold uppercase tracking-wider text-mute">Gestão de marcação</p>
        <h1 className="mt-2 text-2xl font-extrabold">Cancelar marcação?</h1>
        {estado === "confirmar" && <>
          <p className="mt-3 text-mute">Este link permite cancelar apenas a marcação associada a ele. Esta ação não pode ser desfeita por este link.</p>
          <button type="button" className="btn-danger mt-6 w-full" onClick={cancelar}>Sim, cancelar marcação</button>
        </>}
        {estado === "a_cancelar" && <p role="status" className="mt-4 text-mute">A processar o cancelamento…</p>}
        {estado === "resultado" && <div role="status"><p className="mt-4">{mensagem}</p><a href="/" className="btn-ghost mt-6 w-full">Fechar</a></div>}
      </section>
    </main>
  );
}
