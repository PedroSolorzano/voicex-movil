#!/bin/zsh
# Arranca el servidor de voz. Uso: ./arrancar.sh   (desde cualquier carpeta)
cd "${0:A:h}" || exit 1
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"   # ffmpeg, tailscale

[[ -x .venv/bin/uvicorn ]] || { echo "Falta el entorno. Ver README.md > Instalación."; exit 1; }

# El token vive en .token (ignorado por git). Se crea una vez y se reutiliza.
[[ -s .token ]] || { openssl rand -hex 16 > .token; chmod 600 .token; echo "Token nuevo creado en tools/mlx/.token"; }
export VOZ_TOKEN="$(cat .token)"

PUERTO="${VOZ_PUERTO:-8765}"

# El servidor escucha solo en loopback: nadie en la WiFi llega al puerto. El
# teléfono entra por Tailscale, que reenvía el puerto de la IP 100.x del Mac a
# 127.0.0.1. Con --bg la regla queda guardada en Tailscale y sobrevive a cerrar
# la terminal y a reiniciar; repetirla aquí es idempotente y la repone si alguien
# hizo `tailscale serve reset`. Nunca `funnel`: eso lo publicaría en internet.
TS_IP=""
if command -v tailscale >/dev/null; then
  if tailscale serve --bg --tcp "$PUERTO" "tcp://127.0.0.1:$PUERTO" >/dev/null 2>&1; then
    TS_IP="$(tailscale ip -4 2>/dev/null)"
  fi
fi
if [[ -n "$TS_IP" ]]; then
  echo "Servidor de voz en http://${TS_IP}:${PUERTO} (Tailscale) y http://127.0.0.1:${PUERTO}  (token en tools/mlx/.token)"
else
  echo "AVISO: no se pudo configurar 'tailscale serve' (¿Tailscale apagado?). El servidor" >&2
  echo "       queda solo en 127.0.0.1:${PUERTO} y el teléfono NO va a llegar: la app" >&2
  echo "       se repliega a Edge sin avisar. Levanta Tailscale y vuelve a arrancar." >&2
fi

# caffeinate -i: que el Mac no se duerma mientras sirve.
exec caffeinate -i .venv/bin/uvicorn server:app --host 127.0.0.1 --port "$PUERTO"
