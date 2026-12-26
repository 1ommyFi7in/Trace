package service

import (
	"regexp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"local/trace/internal/store"
)

type parseInput struct {
	parsedEntry
	text, projectName string
	ambiguousProject  bool
	people            map[int]personMatch
}

type personMatch struct {
	card      parsedCard
	end       int
	ambiguous bool
}

var (
	ownerLabel = regexp.MustCompile(`(?:^|[^\pL\pN_])(?:ответственн(?:ый|ая)|исполнитель|владелец|owner|assignee)\s*[:=—–-]?\s*@?$`)
	mention    = regexp.MustCompile(`@[\pL\pN_-]+`)
)

func wordRune(r rune) bool {
	return unicode.IsLetter(r) || unicode.IsDigit(r) || unicode.IsMark(r) || r == '_'
}

func (p *parseInput) matchName(name string, found func(int, int)) {
	if name == "" {
		return
	}
	for offset := 0; offset < len(p.text); {
		at := strings.Index(p.text[offset:], name)
		if at < 0 {
			return
		}
		start := offset + at
		end := start + len(name)
		offset = end
		left, _ := utf8.DecodeLastRuneInString(p.text[:start])
		right, _ := utf8.DecodeRuneInString(p.text[end:])
		if wordRune(left) || wordRune(right) || left == '@' && right == '-' {
			continue
		}
		found(start, end)
	}
}

func (p *parseInput) matchCard(card store.ParseCard) {
	name := normalizeInput(card.Name)
	ref := parsedCard{ID: card.ID, Name: card.Name}
	if card.Project {
		key := normalizeInput(card.JiraKey)
		if p.projectName != "" {
			if name == p.projectName || key == p.projectName || key != "" && strings.HasPrefix(p.projectName, key+"-") && isIssueNumber(p.projectName[len(key)+1:]) {
				p.matchProject(ref)
			}
			return
		}
		for _, term := range []string{name, key} {
			p.matchName(term, func(start, end int) {
				if start == 0 || p.text[start-1] != '@' {
					p.matchProject(ref)
				}
			})
		}
		return
	}
	if p.people == nil {
		p.people = make(map[int]personMatch)
	}
	parts := strings.Fields(name)
	if len(parts) == 0 {
		return
	}
	for _, alias := range personAliases(parts) {
		p.matchName(alias, func(start, end int) {
			if start > 0 && p.text[start-1] == '#' {
				return
			}
			prev := p.people[start]
			if end > prev.end {
				p.people[start] = personMatch{card: ref, end: end}
			} else if end == prev.end && prev.card.ID != ref.ID {
				prev.ambiguous = true
				p.people[start] = prev
			}
		})
	}
}

func isIssueNumber(s string) bool {
	return s != "" && strings.Trim(s, "0123456789") == ""
}

func (p *parseInput) matchProject(ref parsedCard) {
	if p.ambiguousProject {
		return
	}
	if p.Project != nil && p.Project.ID != ref.ID {
		p.Project = nil
		p.ambiguousProject = true
		p.warn("Неоднозначный проект")
		return
	}
	p.Project = &ref
}

// Match the full name and the first name, with common Russian case endings.
// Colliding spellings remain ambiguous even when one is a literal match.
func personAliases(parts []string) []string {
	name := parts[0]
	aliases := []string{strings.Join(parts, " "), name}
	if utf8.RuneCountInString(name) < 3 {
		return aliases
	}
	last, size := utf8.DecodeLastRuneInString(name)
	root := name[:len(name)-size]
	var endings []string
	switch last {
	case 'а':
		endings = []string{"ы", "и", "е", "у", "ой", "ою"}
	case 'я':
		endings = []string{"и", "е", "ю", "ей", "ею"}
	case 'й', 'ь':
		endings = []string{"я", "ю", "ем", "е"}
	default:
		if strings.ContainsRune("бвгджзклмнпрстфхцчшщ", last) {
			root = name
			endings = []string{"а", "у", "ом", "е"}
		}
	}
	for _, ending := range endings {
		form := root + ending
		aliases = append(aliases, form)
		if len(parts) > 1 {
			aliases = append(aliases, form+" "+strings.Join(parts[1:], " "))
		}
	}
	return aliases
}

func (p *parseInput) finish() parsedEntry {
	if p.projectName != "" && p.Project == nil && !p.ambiguousProject {
		p.warn("Проект не найден")
	}
	starts := make([]int, 0, len(p.people))
	for start := range p.people {
		starts = append(starts, start)
	}
	slices.Sort(starts)
	seen := make(map[string]bool)
	end := 0
	ownerAmbiguous := false
	for _, start := range starts {
		if start < end {
			continue
		}
		match := p.people[start]
		end = match.end
		isOwner := ownerLabel.MatchString(p.text[:start])
		if match.ambiguous {
			p.warn("Неоднозначное имя")
			ownerAmbiguous = ownerAmbiguous || isOwner
			continue
		}
		if !seen[match.card.ID] {
			p.People = append(p.People, match.card)
			seen[match.card.ID] = true
		}
		if isOwner {
			if p.Owner != nil && p.Owner.ID != match.card.ID {
				ownerAmbiguous = true
			}
			p.Owner = &match.card
		}
	}
	for _, span := range mention.FindAllStringIndex(p.text, -1) {
		if _, ok := p.people[span[0]+1]; !ok {
			p.warn("Человек не найден")
			ownerAmbiguous = ownerAmbiguous || ownerLabel.MatchString(p.text[:span[0]])
		}
	}
	if ownerAmbiguous {
		p.Owner = nil
		p.warn("Неоднозначный ответственный")
	}
	if p.Kind == "waiting" && p.Owner == nil {
		p.warn("Укажите ответственного")
	}
	return p.parsedEntry
}
