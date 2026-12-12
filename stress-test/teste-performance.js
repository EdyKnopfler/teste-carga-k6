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

export default function() {
  // 1. Simula Cadastro (Escrita) - 20% das vezes
  if (Math.random() < 0.2) {
    let payload = JSON.stringify({
      nome: `Amigo ${__VU}-${__ITER}`,
      dataNascimento: '1990-01-01',
      preferencias: ['Go', 'Docker', 'Performance']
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
    // Termos aleatórios para evitar que o banco cacheie tudo
    const termos = ['Amigo', 'Performance', 'a', 'z']; 
    const termo = termos[Math.floor(Math.random() * termos.length)];
    
    let res = http.get(`${BASE_URL}/amigos?q=${termo}`, {
      tags: { rota: 'busca', name: `${BASE_URL}/amigos?q=` },  // name: agrupa as URLs nas métricas
    });
    check(res, { 'busca ok': (r) => r.status === 200 });
  }
}