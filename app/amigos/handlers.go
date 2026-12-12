package amigos

// *** SÓ MANJA QUANTOS PROBLEMAS DE PERFORMANCE, POTENCIAIS OU REAIS, TEMOS NESTE ARQUIVO!

import (
	"encoding/json"
	"errors"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/gin-gonic/gin"
	"gorm.io/gorm"
)

type cadastroAmigos struct {
	DB *gorm.DB
}

type AmigoDTO struct {
	ID             string   `json:"id,omitempty"`
	Nome           string   `json:"nome" binding:"required"`
	DataNascimento string   `json:"dataNascimento" binding:"required"`
	Preferencias   []string `json:"preferencias"`
}

func Inicializar(DB *gorm.DB, router *gin.Engine) {
	amigos := &cadastroAmigos{DB: DB}

	DB.AutoMigrate(&Amigo{})
	DB.AutoMigrate(&Preferencia{})

	router.POST("/amigos", amigos.inserir)
	router.GET("/amigos", amigos.buscar)
	router.GET("/amigos/:id", amigos.buscarPorId)
}

func (cadastro *cadastroAmigos) inserir(c *gin.Context) {
	var dto AmigoDTO

	// Ficar (des)serializando tudo em JSON vai consumir boa parte da CPU
	if err := c.ShouldBindJSON(&dto); err != nil {
		c.JSON(400, gin.H{"error": "Dados inválidos: " + err.Error()})
		return
	}

	dataNasc, err := time.Parse("2006-01-02", dto.DataNascimento)

	if err != nil {
		c.JSON(400, gin.H{"error": "Formato de data inválido. Use AAAA-MM-DD"})
		return
	}

	novoAmigo := Amigo{
		Nome:           dto.Nome,
		DataNascimento: dataNasc,
		// OTIMIZADO: pré-alocação do espaço evita realocações, GC, ...
		Preferencias: make([]Preferencia, len(dto.Preferencias)),
	}

	for i := range dto.Preferencias {
		novoAmigo.Preferencias[i].Nome = dto.Preferencias[i]
	}

	// Peso do ORM
	if err := cadastro.DB.Create(&novoAmigo).Error; err != nil {
		c.JSON(500, gin.H{"error": "Erro ao salvar no banco: " + err.Error()})
		return
	}

	c.JSON(201, novoAmigo)
}

const tamanhoMinimoBusca = 3

// No LIKE/ILIKE do Postgres, % e _ são curingas e \ é o caractere de escape padrão
var escaparCuringas = strings.NewReplacer(`\`, `\\`, `%`, `\%`, `_`, `\_`)

func (cadastro *cadastroAmigos) buscar(c *gin.Context) {
	termo := strings.TrimSpace(c.Query("q"))

	// OTIMIZADO: termos com menos de 3 caracteres são recusados antes de chegar ao banco.
	// Casam com boa parte da tabela, não servem para quem busca e não usam o índice
	// trigrama (que precisa de pelo menos 3 caracteres): são só carga, inclusive para abuso.
	if utf8.RuneCountInString(termo) < tamanhoMinimoBusca {
		c.JSON(400, gin.H{"error": "O parâmetro de busca 'q' precisa ter pelo menos 3 caracteres"})
		return
	}

	paginasStr := c.DefaultQuery("p", "1")
	paginas, err := strconv.Atoi(paginasStr)

	if err != nil || paginas < 1 {
		paginas = 1
	}

	const limite = 20
	offset := (paginas - 1) * limite

	// OTIMIZADO: criado índice trigrama GIN
	// Curingas digitados pelo usuário viram texto literal: sem isso, "%%%" ou "___"
	// passariam pela regra dos 3 caracteres e casariam com a tabela inteira.
	searchQuery := "%" + escaparCuringas.Replace(termo) + "%"

	// OTIMIZADO: uma query só em vez de Find + Preload("Preferencias").
	// O Preload fazia uma segunda ida ao banco por busca e preenchia as structs
	// por reflexão (~32% da CPU do app no pprof). Aqui o banco já devolve os
	// nomes das preferências agregados em JSON, que vai direto para a resposta.
	rows, err := cadastro.DB.Raw(sqlBusca, searchQuery, limite, offset).Rows()

	if err != nil {
		c.JSON(500, gin.H{"error": "Erro ao realizar busca: " + err.Error()})
		return
	}

	defer rows.Close()

	// OTIMIZADO: capacidade pré-alocada para o tamanho máximo da página
	amigosDTO := make([]amigoBuscaDTO, 0, limite)

	for rows.Next() {
		var dto amigoBuscaDTO
		var dataNascimento time.Time
		var preferencias []byte

		if err := rows.Scan(&dto.ID, &dto.Nome, &dataNascimento, &preferencias); err != nil {
			c.JSON(500, gin.H{"error": "Erro ao ler resultado da busca: " + err.Error()})
			return
		}

		dto.DataNascimento = dataNascimento.Format("2006-01-02")
		dto.Preferencias = preferencias
		amigosDTO = append(amigosDTO, dto)
	}

	if err := rows.Err(); err != nil {
		c.JSON(500, gin.H{"error": "Erro ao realizar busca: " + err.Error()})
		return
	}

	c.JSON(200, amigosDTO)
}

// Amigos que casam com o termo (paginados) e os nomes das suas preferências.
// Subselect por amigo (usa o índice em preferencia.id_amigo) em vez de JOIN + GROUP BY:
// o plano é mais barato de montar, o que importa porque cada execução é planejada
// (plan_cache_mode=force_custom_plan), e não há reordenação das linhas pelo GROUP BY.
const sqlBusca = `
SELECT a.id::text,
       a.nome,
       a.data_nascimento,
       (SELECT coalesce(json_agg(p.nome), '[]'::json)
        FROM preferencia p
        WHERE p.id_amigo = a.id)::text
FROM amigos a
WHERE a.nome ILIKE ?
LIMIT ? OFFSET ?`

// Mesmo formato de AmigoDTO na resposta, mas com as preferências já em JSON
// (vindas do banco), sem decodificar e codificar de novo
type amigoBuscaDTO struct {
	ID             string          `json:"id"`
	Nome           string          `json:"nome"`
	DataNascimento string          `json:"dataNascimento"`
	Preferencias   json.RawMessage `json:"preferencias"`
}

func (cadastro *cadastroAmigos) buscarPorId(c *gin.Context) {
	id := c.Param("id")

	var amigo Amigo

	if err := cadastro.DB.Preload("Preferencias").First(&amigo, "id = ?", id).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			c.JSON(404, gin.H{"error": "Amigo não encontrado"})
			return
		}

		c.JSON(500, gin.H{"error": "Erro ao buscar no banco: " + err.Error()})
		return
	}

	c.JSON(200, mapToDTO(amigo))
}

func mapToDTO(amigo Amigo) AmigoDTO {
	preferencias := make([]string, len(amigo.Preferencias))

	for i, p := range amigo.Preferencias {
		preferencias[i] = p.Nome
	}

	return AmigoDTO{
		ID:             amigo.ID.String(),
		Nome:           amigo.Nome,
		DataNascimento: amigo.DataNascimento.Format("2006-01-02"),
		Preferencias:   preferencias,
	}
}
