import http from 'k6/http';
import { check } from 'k6';

export const options = {
  scenarios: {
    capacidade: {
      executor: 'ramping-arrival-rate',
      startRate: 10, timeUnit: '1s',
      preAllocatedVUs: 50, maxVUs: 300,
      stages: [
        { target: 50,  duration: '1m' },
        { target: 150, duration: '2m' },
        { target: 300, duration: '2m' },
      ],
    },
  },
  thresholds: {
    http_req_duration: ['p(95)<500'],
    'http_req_duration{rota:busca}': ['p(95)<500'],
    'http_req_duration{rota:cadastro}': ['p(95)<500'],
  },
};

const BASE_URL = 'http://app:8080';

// Mesmas listas do limpar-e-popular.sql: cadastros e buscas seguem a distribuição dos dados
const NOMES = ['Ana', 'Bruno', 'Carlos', 'Daniela', 'Eduardo', 'Fernanda', 'Gabriel', 'Helena'];
const SOBRENOMES = ['Silva', 'Santos', 'Oliveira', 'Souza', 'Pereira', 'Ferreira', 'Almeida', 'Costa'];
const PREFERENCIAS = ['Go', 'Java', 'Python', 'Docker', 'Kubernetes', 'Cloud', 'Rust', 'SQL'];
// Nomes que não existem na base: buscas sem resultado também acontecem
const INEXISTENTES = ['Joaquim', 'Beatriz', 'Xavier', 'Yolanda', 'Wagner'];

const sortear = (lista) => lista[Math.floor(Math.random() * lista.length)];

// Termo de busca parecido com o que uma pessoa digitaria
function termoDeBusca() {
  const r = Math.random();
  let termo;
  if (r < 0.40) termo = sortear(NOMES);                                    // nome:      "Helena"
  else if (r < 0.65) termo = sortear(SOBRENOMES);                          // sobrenome: "Oliveira"
  else if (r < 0.80) {                                                     // início:    "Fer", "Gabr"
    const palavra = sortear(NOMES.concat(SOBRENOMES));
    termo = palavra.slice(0, 3 + Math.floor(Math.random() * 2));
  }
  else if (r < 0.90) termo = `${sortear(NOMES)} ${sortear(SOBRENOMES)}`;  // completo:  "Ana Silva"
  else termo = sortear(INEXISTENTES);                                      // sem resultado
  return Math.random() < 0.5 ? termo.toLowerCase() : termo;               // metade digita em minúsculas
}

export default function() {
  // 1. Simula Cadastro (Escrita) - 20% das vezes
  if (Math.random() < 0.2) {
    let payload = JSON.stringify({
      // Nomes no mesmo formato do seed: os cadastros não ficam concentrados num termo só
      nome: `${sortear(NOMES)} ${sortear(SOBRENOMES)} ${__VU}-${__ITER}`,
      dataNascimento: '1990-01-01',
      preferencias: [sortear(PREFERENCIAS), sortear(PREFERENCIAS), sortear(PREFERENCIAS)]
    });
    
    let params = {
      headers: { 'Content-Type': 'application/json' },
      tags: { rota: 'cadastro' },
    };
    let res = http.post(`${BASE_URL}/amigos`, payload, params);
    check(res, { 'cadastro ok': (r) => r.status === 201 });
  }

  // 2. Simula Busca (Leitura + ILIKE) - 80% das vezes
  else {
    const termo = encodeURIComponent(termoDeBusca());
    let res = http.get(`${BASE_URL}/amigos?q=${termo}`, {
      tags: { rota: 'busca', name: `${BASE_URL}/amigos?q=` },  // name: agrupa as URLs nas métricas
    });
    check(res, { 'busca ok': (r) => r.status === 200 });
  }
}