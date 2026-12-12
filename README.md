# Teste de carga com k6


## 1. Recursos 

Restritos no `docker-compose.yml`:

* 0.5 CPU + 256MB RAM para aplicação web
* 1.0 CPU + 512MB RAM para banco de dados (era 0.5 CPU nos resultados das seções 4.1 e 4.2)

## 2. Tags

- `versao_lenta`
- `versao_otimizada_1`: índice, paginação e otimizações de código
- `versao_otimizada_2`: pool de conexões

Cheque [o arquivo `app/amigos/handlers.go` na versão lenta](https://github.com/EdyKnopfler/teste-carga-k6/commit/97accfc9a872a461f62ca2b2129958ed5a812fa7) para ver problemas de performance e possíveis pontos de otimização documentados.

## 3. Scripts

- `limpar-e-popular.sql`: massa de dados inicial
- `rodar-stress-test.sh`: comando para rodar o k6

## 4. Etapas de otimização

Resultado inicial:

```
TOTAL RESULTS 


checks_total.......: 580     3.998776/s

checks_succeeded...: 100.00% 580 out of 580

checks_failed......: 0.00%   0 out of 580



✓ busca ok

✓ cadastro ok


HTTP

http_req_duration..............: avg=4.7s min=14.85ms med=2.45s max=29.87s p(90)=12.47s p(95)=17.23s

  { expected_response:true }...: avg=4.7s min=14.85ms med=2.45s max=29.87s p(90)=12.47s p(95)=17.23s

http_req_failed................: 0.00%  0 out of 580

http_reqs......................: 580    3.998776/s



EXECUTION

iteration_duration.............: avg=5.7s min=1.01s   med=3.45s max=30.88s p(90)=13.47s p(95)=18.23s

iterations.....................: 580    3.998776/s

vus............................: 1      min=1        max=50

vus_max........................: 50     min=50       max=50



NETWORK

data_received..................: 169 MB 1.2 MB/s

data_sent......................: 72 kB  494 B/s
```

### 4.1 Melhorar os algoritmos

* Tag: `versao_otimizada_1`

#### 4.1.1 O famigerado `ILIKE '%texto%'`

Usamos um [índice invertido](https://en.wikipedia.org/wiki/Inverted_index) (*GIN: Generalized Inverted Index*) para busca textual:

```sql
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE INDEX idx_amigos_nome_trgm ON amigos USING gin (nome gin_trgm_ops);
```

#### 4.1.2 Paginação nas consultas

A primeira versão aceitava qualquer busca textual e devolvia todas as linhas encontradas.

#### 4.1.3 Evitando alocação dinâmica de memória

Quando já sabemos quantos elementos há no DTO, podemos alocar antecipadamente no objeto entidade (e vice-versa). Evitamos realocação dinâmica por `append` executado em loop, que num cenário de estresse pode forçar o Garbage Collector.

#### 4.1.4 Resultados

```
TOTAL RESULTS 


checks_total.......: 1693    12.052844/s

checks_succeeded...: 100.00% 1693 out of 1693

checks_failed......: 0.00%   0 out of 1693



✓ busca ok

✓ cadastro ok



HTTP

http_req_duration..............: avg=833.35ms min=3.64ms med=291.22ms max=7.7s p(90)=2.3s p(95)=3.83s

  { expected_response:true }...: avg=833.35ms min=3.64ms med=291.22ms max=7.7s p(90)=2.3s p(95)=3.83s

http_req_failed................: 0.00%  0 out of 1693

http_reqs......................: 1693   12.052844/s



EXECUTION

iteration_duration.............: avg=1.83s    min=1s     med=1.29s    max=8.7s p(90)=3.3s p(95)=4.83s

iterations.....................: 1693   12.052844/s

vus............................: 1      min=1         max=50

vus_max........................: 50     min=50        max=50



NETWORK

data_received..................: 3.2 MB 23 kB/s

data_sent......................: 204 kB 1.4 kB/s
```

### 4.2 Determinar tamanho ótimo do pool de conexões com banco de dados

* Tag: `versao_otimizada_2`

A falta de limites no pool de conexões causa contenção de recursos no PostgreSQL. Configuramos o tamanho ótimo do pool considerando o limite de hardware (0.5 vCPU):

* `SetMaxOpenConns(25)`: evita que o banco gaste mais tempo trocando contextos do que processando queries.
* `SetMaxIdleConns (10)`: mantém conexões prontas, eliminando o custo de handshake em cada requisição.


#### 4.2.1 Resultados

```
TOTAL RESULTS 


checks_total.......: 2286    16.235222/s

checks_succeeded...: 100.00% 2286 out of 2286

checks_failed......: 0.00%   0 out of 2286



✓ busca ok

✓ cadastro ok



HTTP

http_req_duration..............: avg=351.45ms min=2.92ms med=87.92ms max=3.7s p(90)=1.09s p(95)=1.9s

  { expected_response:true }...: avg=351.45ms min=2.92ms med=87.92ms max=3.7s p(90)=1.09s p(95)=1.9s

http_req_failed................: 0.00%  0 out of 2286

http_reqs......................: 2286   16.235222/s



EXECUTION

iteration_duration.............: avg=1.35s    min=1s     med=1.08s   max=4.7s p(90)=2.09s p(95)=2.9s

iterations.....................: 2286   16.235222/s

vus............................: 1      min=1         max=50

vus_max........................: 50     min=50        max=50



NETWORK

data_received..................: 4.3 MB 30 kB/s

data_sent......................: 281 kB 2.0 kB/s
```

### 4.3 Medir antes de otimizar: novo teste, instrumentação e índice na FK

#### 4.3.1 O teste antigo tinha um teto

Com `sleep(1)` entre requisições e no máximo 50 VUs, o script antigo nunca passaria de ~21,8 req/s, mesmo com latência zero. A versão 4.2 já chegava a 75% desse teto: o req/s tinha deixado de medir o sistema e passado a medir o script. Além disso, quando o app ficava lento os VUs mandavam menos requisições e a fila ficava escondida (*coordinated omission*).

Mudanças no teste:

* **Taxa de chegada** (`ramping-arrival-rate`): o k6 manda requisições numa taxa fixa (10 → 300 req/s), não importa quanto o app demore. A saturação aparece em `dropped_iterations`, as iterações que o k6 não conseguiu iniciar por falta de VU livre.
* **Thresholds por rota**: as tags `rota:busca` e `rota:cadastro` separam a latência de cada endpoint.
* **Dashboard do k6** exportado em HTML, com as curvas ao longo do tempo. O ponto em que a latência dobra é a capacidade real do sistema.
* **`rodar-stress-test.sh`** faz a rodada completa: sobe e recompila o que mudou, repopula o banco (com `ANALYZE` no final), roda o k6 e junta relatório, uso de CPU, logs do pool e estatísticas de queries em `resultados/<data-hora>/`.

#### 4.3.2 Instrumentação

* **Pool de conexões**: o log `[Pool]` mostra, a cada 5 s, quantas requisições esperaram por conexão, quanto tempo esperaram e o tamanho médio da fila (calculado pela Lei de Little: tempo total de espera ÷ duração do intervalo).
* **CPU dos containers**: `/sys/fs/cgroup/cpu.stat`, lido antes e depois do teste, mostra a CPU usada e em quantos períodos o container foi estrangulado (*throttled*) por bater no limite do `docker-compose.yml`.
* **`pg_stat_statements`**: tempo de execução e de planejamento de cada query no Postgres.

#### 4.3.3 Achados

* **A latência era quase toda fila.** Sem concorrência, uma requisição levava ~15 ms. Na saturação, a mediana passava de 3 s. Os logs do pool mostraram ~270 requisições paradas esperando uma das 25 conexões.
* **O gargalo era a CPU do banco, não a do app.** O app usou ~20% da cota e quase nunca foi estrangulado. O banco ficou no teto, estrangulado em ~70% dos períodos, consumindo ~25 ms de CPU por requisição.
* **Faltava índice na chave estrangeira.** O Postgres não indexa colunas de FK automaticamente (o MySQL/InnoDB indexa), e o `AutoMigrate` do GORM cria a constraint mas não o índice. Cada `Preload("Preferencias")` lia a tabela `preferencia` inteira, e ela crescia a cada cadastro feito pelo teste. Por isso a vazão caía com o tempo.

#### 4.3.4 Melhoria: índice em `preferencia.id_amigo`

```go
IDAmigo uuid.UUID `gorm:"type:uuid;index"`
```

O preload passou de uma leitura da tabela inteira (~10 ms) para uma busca no índice (~0,5 ms). A CPU do banco por requisição caiu pela metade e a capacidade quase dobrou: de ~40 para ~75 req/s com latência estável. O banco continua sendo o gargalo, e os próximos passos vão olhar para ele.

#### 4.3.5 De brinde: build em 1,6 s

O `go build -a` do `Dockerfile` forçava a recompilação de todas as dependências e anulava o cache de build. Sem ele, um rebuild depois de mudar só o código caiu de ~59 s para ~1,6 s.


### 4.4 Pool menor e um plano de execução por busca

#### 4.4.1 Antes de comparar: quanto os resultados variam

Rodando a mesma configuração três vezes, a capacidade variou entre ~60 e ~85 req/s (±15%). Num notebook, diferenças menores que isso entre duas rodadas não querem dizer nada. Por isso, todas as rodadas de comparação foram feitas com o turbo da CPU desligado, que deixa a frequência fixa. Ganhos pequenos só valem depois de repetir a rodada.

#### 4.4.2 Pool menor: a hipótese não se confirmou

Depois da dobra, a vazão caía para cerca de metade da capacidade, e o banco passava a gastar o dobro de CPU por requisição. A suspeita era a disputa entre 25 processos do Postgres pela mesma 1 CPU: quando a cota acaba, o Linux congela o container inteiro, inclusive processos que seguram locks internos do Postgres (*lock holder preemption*).

O pool foi reduzido de 25 para 4 conexões, com `MaxIdleConns = MaxOpenConns`, para nenhuma conexão ser fechada e reaberta quando a carga oscila. A queda continuou, então a hipótese caiu. Mesmo assim, o pool menor foi mantido: não piorou nada nas medições, cada query termina mais rápido e o Postgres usa menos memória.

#### 4.4.3 O plano genérico ignorava o índice trigrama

O `pg_stat_statements` mostrou o ILIKE com ~96% do tempo do banco e uma pista: **cerca de 200 planejamentos para mais de 10.000 execuções**.

O pgx (driver por baixo do GORM) usa *prepared statements*. O Postgres planeja as primeiras 5 execuções com o valor real do parâmetro e, depois disso, pode passar a reaproveitar um **plano genérico**, montado sem conhecer o termo buscado. Para `nome ILIKE $1 LIMIT $2`, o genérico é sempre `Seq Scan`. Em termos que casam com poucas linhas, como `'Performance'`, isso significa ler a tabela inteira (~14 ms) em vez de usar o índice trigrama (~1,4 ms).

O `EXPLAIN` no psql não mostrava o problema: com o termo escrito direto na query, o plano usava o índice. Só reproduzindo o caminho do app, com `PREPARE` e `EXECUTE`, aparece o plano que ele de fato executa.

Correção, na string de conexão:

```go
dsn += " plan_cache_mode=force_custom_plan"
```

Cada execução passa a ser planejada com o termo real. Planejar sempre custa ~6% do tempo de execução, e em troca:

* a CPU do banco por requisição caiu ~40%;
* a capacidade foi de ~55 para ~95 req/s, com p95 de 7 ms até a dobra;
* depois da dobra, a vazão fica perto da capacidade em vez de cair para a metade.

O ILIKE continua dominando o banco por causa da busca por `'Amigo'`: o planejador estima que vai achar 20 linhas logo no início da tabela, mas as que casam estão todas no fim. Esse caso era um artefato do próprio teste (veja 4.5).

**Lição:** um índice é uma opção que o planejador pode recusar. Para saber se ele está sendo usado, confira o plano que roda de verdade, pelo caminho do app.


### 4.5 Mudança no teste: buscas realistas (não é ganho da aplicação)

Esta etapa **não mexeu na aplicação**, só no teste. Os números mudaram muito, mas a melhora é do teste: antes ele forçava um gargalo com um caso que não representava nenhum uso real.

#### 4.5.1 O que estava errado no teste antigo

* **Termos de busca artificiais**: `'Amigo'`, `'Performance'`, `'a'` e `'z'`. `'Performance'` nunca casava com nada. `'a'` casava com quase tudo. `'Amigo'` só casava com as linhas inseridas pelo próprio teste.
* **Cadastros com cardinalidade artificial**: todos os cadastros eram "Amigo X-Y". Isso poluía a tabela com milhares de nomes de um único padrão, todos concentrados no fim dela, porque eram as linhas mais recentes.

Com essa combinação, o `LIMIT 20` enganava o planejador. Pelas estatísticas, 1 em cada 4 linhas casava com `'Amigo'`, então ele apostava que acharia 20 lendo do início. Mas essas linhas estavam todas no fim, e a leitura passava pelos 10.000 nomes do seed sem achar nada.

#### 4.5.2 Uma otimização que ficou de fora

Uma CTE `MATERIALIZED` resolvia o caso `'Amigo'` (14 ms → 2,4 ms), porque faz o planejador ignorar o `LIMIT` e usar o índice trigrama. Mas deixava os termos espalhados pela tabela mais lentos (0,2 ms → 0,8 ms), e a troca piora com tabelas maiores. Seria uma otimização **ajustada ao formato do dado** (e, neste caso, a um dado que só existia por causa do teste), então não foi aplicada. A regra adotada: otimizar casos gerais, não distribuições específicas de dados.

#### 4.5.3 O teste novo

* **Buscas** parecidas com o que uma pessoa digitaria: primeiro nome, sobrenome, começo de nome (3 a 4 letras), nome completo e nomes que não existem na base, metade em minúsculas.
* **Cadastros** no mesmo formato do seed (`Fernanda Costa 12-34`), com preferências sorteadas.

Uma distribuição aleatória ainda não é o uso real. Para isso seria preciso registrar os termos buscados em produção, onde poucos termos costumam concentrar a maior parte das buscas. Mas é bem melhor do que um exemplo simplista que não reflete nada e distorce os dados.

#### 4.5.4 O que mudou no diagnóstico

Com buscas realistas, o banco deixou de ser o gargalo: o ILIKE ficou barato, e a CPU do banco ficou com folga. **O gargalo passou a ser a CPU do app**, que gasta ~3,3 ms por requisição desde o início, mas nunca tinha chegado ao limite porque o banco esgotava antes. A partir daqui, as otimizações se voltam para o app, começando por medir onde ele gasta CPU.

### 4.6 Uma query só para a busca

#### 4.6.1 Onde o app gastava CPU

O pprof mostrou que boa parte da CPU do app ia para o GORM: o `Find` + `Preload` fazia duas queries por busca (amigos e depois preferências), refletia structs, montava mapas para casar uma tabela com a outra e só então convertia o resultado para o DTO.

#### 4.6.2 Melhoria: SQL escrito à mão, com as preferências já em JSON

A busca passou a ser uma query só, escrita à mão. As preferências vêm de um subselect correlacionado que já devolve o array em JSON (`json_agg`). O app só lê as colunas e repassa esse JSON pronto (`json.RawMessage`), sem decodificar e recodificar.

Antes de medir, as respostas foram comparadas com as da versão antiga na mesma base: mesmo conteúdo e mesma ordem.

A primeira versão usava `JOIN` + `GROUP BY`. Ela cortou ~40% da CPU do app por requisição, mas **aumentou a CPU do banco**: o planejamento dessa query era mais caro (lembrando que, desde a seção 4.4, toda execução é planejada) e sozinho chegava a ~40% do custo da busca. O subselect tem um plano mais simples, mais barato de planejar, e preserva a ordem física das linhas, como a versão antiga.

#### 4.6.3 Resultado

* A CPU do app por requisição caiu ~40%, e a do banco também caiu um pouco em relação à versão com `JOIN`.
* O ponto em que o sistema começa a acumular fila subiu de ~155 para ~200 req/s.
* **O gargalo voltou para o banco.** Na capacidade máxima, o app usa ~75% da cota de CPU dele, e o banco usa a cota inteira.

#### 4.6.4 Questões em aberto

* **A CPU do banco medida pelo cgroup é ~3× o custo das queries medido com o banco ocioso.** Parte da diferença vem de trabalho que não aparece nas queries. Por exemplo, o autovacuum e o autoanalyze rodaram cerca de 100 vezes em 5 minutos, porque os cadastros aumentam as tabelas em ~65% durante o teste.
* **Quedas temporárias de vazão** (de ~220 para ~100 req/s) aparecem em todas as rodadas, com qualquer versão da query. Uma rodada com a CPU amostrada a cada segundo e o log de autovacuum e checkpoints mostrou que:
  * durante a queda, o banco usa a cota inteira de CPU e entrega metade das requisições, ou seja, cada uma custa ~5× mais CPU no banco. O app, o k6 e a máquina ficam com folga;
  * as duas quedas terminaram 1 a 2 s depois do autovacuum/autoanalyze da tabela `amigos`.

  Os cadastros vão deixando o banco menos eficiente até a manutenção arrumar a casa: as estatísticas envelhecem, e a lista de pendências do índice trigrama cresce. Com a CPU tão apertada, essa perda vira fila. O mecanismo exato não foi confirmado, e a investigação parou aqui: num ambiente tão limitado, algum gargalo sempre vai existir.
* **Buscas por nome completo custam várias vezes mais que as outras** (2 a 7 ms de execução, contra ~0,5 ms), com ou sem o índice trigrama, porque `ILIKE '%nome sobrenome%'` precisa conferir muitas linhas candidatas. É um custo da busca por substring, não do plano.

### 4.7 Redistribuir CPU e o tamanho do cobertor

Com o gargalo no banco e o app usando ~75% da cota dele na capacidade máxima, a CPU foi redistribuída: **0,4 para o app e 1,1 para o banco**, mantendo o total de 1,5 CPU. Em produção, dar um pouco mais de recurso a quem está pedindo costuma valer mais do que passar horas tentando otimizar sem saber por onde.

#### 4.7.1 Até onde dá para redistribuir

Com o total fixo, o teto teórico é **total de CPU ÷ custo de CPU por requisição (app + banco)**, e ele só é atingido quando cada lado recebe uma parte proporcional ao seu custo. A divisão 0,4 / 1,1 já está praticamente nesse ponto: tirar mais CPU do app só passaria o gargalo para ele. Redistribuir rende no máximo uns 10%.

#### 4.7.2 Quando o problema é o tamanho do cobertor

Se o cobertor é pequeno, ou cobre a cabeça ou cobre os pés: o problema é o tamanho do cobertor. Dá para julgar se é o caso quando três coisas valem ao mesmo tempo:

1. **A divisão já é proporcional ao custo**, e mover recurso só troca o gargalo de lugar.
2. **Os dois lados estão perto do limite** na capacidade máxima.
3. **O custo por requisição já está perto do mínimo razoável.**

Aqui, os itens 1 e 2 valem. O item 3 vale no estado normal (~1,1 ms de CPU no app e ~1,9 ms no banco por requisição), mas não durante as quedas temporárias da seção 4.6.4, quando o banco gasta ~5× mais. Ou seja: no estado normal, o limite é o tamanho do cobertor. As quedas são outro problema, alguém puxando o cobertor durante a noite.

#### 4.7.3 Resultado

Deu na mesma, dentro da variação entre rodadas: o total de requisições atendidas e a vazão máxima ficaram praticamente iguais aos de antes da mudança. Ao mesmo tempo, o app passou a ser estrangulado nos picos, principalmente quando esvazia a fila depois de uma queda. Ou seja, o gargalo mudou de lugar e a capacidade não subiu.

As quedas temporárias continuaram, de novo terminando logo depois do autovacuum/autoanalyze da tabela `amigos`. Dar 10% a mais de CPU ao banco não foi suficiente para absorvê-las.

É a confirmação prática da seção anterior: com 1,5 CPU no total, o cobertor é desse tamanho.

Por isso, a divisão voltou para **0,5 / 1,0**: a mudança não trouxe ganho, tirou a folga do app nos picos, e manter a configuração original deixa todas as rodadas comparáveis.

### 4.8 Barrar buscas inúteis

Duas proteções na entrada da busca, para que termos que não servem a ninguém não cheguem ao banco. Nenhuma das duas muda o resultado do teste de carga, que não gera termos assim, mas ambas fecham portas para abuso: uma busca barata de enviar e cara de responder é exatamente o que um ataque de negação de serviço procura.

* **Pelo menos 3 caracteres** (contados em caracteres, não em bytes, depois de aparar espaços). Termos menores casam com boa parte da tabela, não ajudam quem busca e não usam o índice trigrama, que precisa de pelo menos 3 caracteres. São recusados com 400.
* **Curingas viram texto literal.** No `ILIKE`, `%` casa com qualquer sequência e `_` com qualquer caractere. Sem escapar, `%%%` ou `___` passariam pela regra dos 3 caracteres e casariam com a tabela inteira. Agora `%`, `_` e `\` digitados pelo usuário são escapados e buscados como texto.
