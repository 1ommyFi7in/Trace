// Package searchquery parses the shared search syntax after RPC validation.
package searchquery

import (
	"strings"
	"unicode"
)

type Target int

const (
	All Target = iota
	Person
	Project
	Entry
	Growth
)

type Query struct {
	Target Target
	Kind   string
	// Text is the primary literal match. Phrases and exclusions are
	// evaluated independently against the two fields of a card.
	Text    string
	Phrases []string
	Exclude []string
	Russian string
	English string
}

var filters = map[string]Query{
	"тип:человек":  {Target: Person},
	"тип:проект":   {Target: Project},
	"тип:запись":   {Target: Entry},
	"тип:задача":   {Target: Entry, Kind: "action"},
	"тип:встреча":  {Target: Entry, Kind: "meeting"},
	"тип:решение":  {Target: Entry, Kind: "decision"},
	"тип:риск":     {Target: Entry, Kind: "risk"},
	"тип:ожидание": {Target: Entry, Kind: "waiting"},
	"тип:входящие": {Target: Entry, Kind: "inbox"},
}

// Parse expects a trimmed, lowercased string. An empty Text denotes an
// empty result, including filters and exclusions without a positive term.
func Parse(input string) Query {
	return ParseWithGrowth(input, false)
}

func ParseWithGrowth(input string, includeGrowth bool) Query {
	var q Query
	var words []string
	plain := true
	processed := false
	for inputPart := input; inputPart != ""; {
		token, rest, quoted, negative := nextToken(inputPart)
		inputPart = strings.TrimLeftFunc(rest, unicode.IsSpace)
		filter := filters[token]
		if includeGrowth && token == "тип:заявка" {
			filter.Target = Growth
		}
		switch {
		case negative:
			q.Exclude = append(q.Exclude, token)
		case quoted:
			q.Phrases = append(q.Phrases, token)
		case filter.Target != All:
			if q.Target != All && (filter.Target != q.Target || filter.Kind != q.Kind) {
				return Query{}
			}
			q.Target, q.Kind = filter.Target, filter.Kind
		default:
			words = append(words, token)
			for _, r := range token {
				if !unicode.IsLetter(r) && !unicode.IsDigit(r) {
					plain = false
				}
			}
			continue
		}
		processed = true
	}
	if len(words) == 0 {
		if len(q.Phrases) > 0 {
			q.Text = q.Phrases[0]
			q.Phrases = append([]string(nil), q.Phrases[1:]...)
		}
		return q
	}
	q.Text = input
	if processed {
		q.Text = strings.Join(words, " ")
	}
	if !plain {
		return q
	}
	var ru, en []string
	for _, word := range words {
		if strings.ContainsFunc(word, isCyrillic) {
			ru = append(ru, word)
		} else {
			en = append(en, word)
		}
	}
	q.Russian, q.English = strings.Join(ru, " "), strings.Join(en, " ")
	return q
}

func isCyrillic(r rune) bool {
	return unicode.Is(unicode.Cyrillic, r)
}

// A quote is syntax only when it encloses a complete token. In particular,
// an unfinished quote and punctuation inside a key remain literal.
func nextToken(input string) (token, rest string, quoted, negative bool) {
	body, negative := strings.CutPrefix(input, "-")
	if strings.HasPrefix(body, "\"") {
		phrase, tail, closed := strings.Cut(body[1:], "\"")
		if closed && strings.TrimSpace(phrase) != "" && (tail == "" || strings.IndexFunc(tail, unicode.IsSpace) == 0) {
			return phrase, tail, true, negative
		}
	}
	token = input
	if end := strings.IndexFunc(input, unicode.IsSpace); end >= 0 {
		token, rest = input[:end], input[end:]
	}
	negative = negative && len(token) > 1
	if negative {
		token = token[1:]
	}
	return token, rest, false, negative
}
