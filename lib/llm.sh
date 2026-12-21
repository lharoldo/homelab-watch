#!/bin/bash
# lib/llm.sh — pergunta a um LLM e imprime a resposta (vazio = indisponível).
#
# Dois backends, escolhidos pelo .env:
#   1) LLM_CMD     — qualquer CLI que leia o prompt do stdin e responda no stdout.
#                    Ex.: LLM_CMD="ollama run llama3.1:8b"
#   2) LLM_API_URL — API compatível com OpenAI (/v1/chat/completions): Ollama, llama.cpp,
#                    vLLM, LM Studio ou um provedor na nuvem. Usa LLM_MODEL e, se houver, LLM_API_KEY.
#
# O LLM nunca executa nada: ele só RACIOCINA. Quem decide se age é o portão determinístico
# (homelab-watch-maos.sh), e o que é crítico sempre volta para o humano.

llm_ask() {   # llm_ask "<prompt>" [timeout_s]
    local prompt="$1" t="${2:-180}"
    if [ -n "${LLM_CMD:-}" ]; then
        printf '%s' "$prompt" | timeout "$t" bash -c "$LLM_CMD" 2>/dev/null
        return
    fi
    [ -n "${LLM_API_URL:-}" ] || return 1
    local body; body=$(python3 -c 'import json,sys
print(json.dumps({"model": sys.argv[1], "temperature": 0.2,
                  "messages": [{"role": "user", "content": sys.argv[2]}]}))' "${LLM_MODEL:-llama3.1:8b}" "$prompt")
    local hdr=(-H "Content-Type: application/json")
    [ -n "${LLM_API_KEY:-}" ] && hdr+=(-H "Authorization: Bearer ${LLM_API_KEY}")
    curl -s --max-time "$t" "${LLM_API_URL%/}/chat/completions" "${hdr[@]}" -d "$body" \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["choices"][0]["message"]["content"])' 2>/dev/null
}
