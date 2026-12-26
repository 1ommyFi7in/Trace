package service

import (
	"context"
	"encoding/json"
	"regexp"
	"slices"
	"strings"
	"time"

	"local/trace/internal/store"
)

type parsedCard struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

type parsedEntry struct {
	Title    string       `json:"title"`
	Kind     string       `json:"kind"`
	Feature  string       `json:"feature,omitempty"`
	Epic     string       `json:"epic,omitempty"`
	Project  *parsedCard  `json:"project,omitempty"`
	People   []parsedCard `json:"people"`
	Owner    *parsedCard  `json:"owner,omitempty"`
	Date     string       `json:"date,omitempty"`
	Time     string       `json:"time,omitempty"`
	DueAt    string       `json:"dueAt,omitempty"`
	Warnings []string     `json:"warnings"`
}

func (p *parsedEntry) warn(message string) {
	if !slices.Contains(p.Warnings, message) {
		p.Warnings = append(p.Warnings, message)
	}
}

func (s *Service) parseEntry(ctx context.Context, params fields) (any, error) {
	body, valid := stringField(params["body"])
	zone, validZone := stringField(params["timeZone"])
	if len(params) != 2 || !valid || len(body) > 16*1024 || strings.TrimSpace(body) == "" ||
		strings.ContainsRune(body, 0) || !validZone || zone == "Local" || !quarterZoneName.MatchString(zone) {
		return nil, store.ErrEntryInvalid
	}
	location, err := time.LoadLocation(zone)
	if err != nil {
		return nil, store.ErrEntryInvalid
	}
	if _, err := s.inspect(ctx); err != nil {
		return nil, err
	}
	now, err := s.now()
	if err != nil {
		return nil, err
	}
	input := parseText(body, now.In(location))
	if err := store.VisitParseCards(ctx, s.pool, input.matchCard); err != nil {
		return nil, err
	}
	result := input.finish()
	data, err := json.Marshal(result)
	if err != nil || len(data) > store.MaxEntryResultBytes {
		return nil, store.ErrEntryOutput
	}
	return result, nil
}

func normalizeInput(value string) string {
	return strings.ReplaceAll(strings.ToLower(strings.Join(strings.Fields(value), " ")), "ё", "е")
}

var (
	fenceStart   = regexp.MustCompile("^(?: {0,3})(`{3,}|~{3,})")
	codeRun      = regexp.MustCompile("`+")
	ignoredText  = regexp.MustCompile(`(?i)(?:[a-z][a-z0-9+.-]*://|www\.|mailto:)[^\s<>]+|[\pL\pN._%+\-]+@[\pL\pN.\-]+|\]\([^\n)]*\)|\b[a-z0-9.-]+\.[a-z]{2,}/[^\s<>]*`)
	kindWord     = regexp.MustCompile(`^[\pL\pN_]+`)
	labelPattern = regexp.MustCompile(`(?i)(?:^|[^\pL\pN_])(фич(?:а|и|у|е|ей|ой)|функциональность|feature|эпик(?:а|у|е|ом)?|epic|проект(?:а|у|е|ом)?|project)(?:[ \t]*[:=—–-][ \t]*|[ \t]+)(«[^»\n]+»|"[^"\n]+"|“[^”\n]+”|„[^“\n]+“)?`)
	labelEnd     = regexp.MustCompile(`(?i)[,;.!?\r\n]|[ \t]+#|(?:^|[ \t]+)(?:@|` +
		`(?:ответственн(?:ый|ая)|исполнитель|владелец|owner|assignee)(?:$|[^\pL\pN_])|` +
		`(?:(?:в|на|к|до|at|on|by)[ \t]+)?(?:` + datePattern.String() + `|` + clockPattern.String() + `)(?:$|[^\pL\pN_]))`)
)

// Mask code before matching labels or directory entries. Equal-length backtick
// runs delimit inline code, including spans containing shorter runs.
func proseOnly(body string) string {
	var out strings.Builder
	var fence string
	for _, line := range strings.Split(body, "\n") {
		marker := fenceStart.FindStringSubmatch(line)
		switch {
		case fence != "":
			if marker != nil && strings.HasPrefix(marker[1], fence) && strings.TrimSpace(line[len(marker[0]):]) == "" {
				fence = ""
			}
		case marker != nil:
			fence = marker[1]
		case strings.HasPrefix(line, "    ") || strings.HasPrefix(strings.TrimLeft(line, " "), "\t"):
		default:
			out.WriteString(line)
		}
		out.WriteByte('\n')
	}
	text := out.String()
	runs := codeRun.FindAllStringIndex(text, -1)
	out.Reset()
	start := 0
	for i := 0; i < len(runs); i++ {
		open := runs[i]
		for j := i + 1; j < len(runs); j++ {
			close := runs[j]
			if close[1]-close[0] == open[1]-open[0] {
				out.WriteString(text[start:open[0]])
				out.WriteByte(' ')
				start, i = close[1], j
				break
			}
		}
	}
	out.WriteString(text[start:])
	return ignoredText.ReplaceAllString(out.String(), " ")
}

func inferKind(text string) string {
	text = strings.TrimLeft(normalizeInput(text), "#*-[] ")
	switch kindWord.FindString(text) {
	case "встреча", "созвон", "митинг", "meeting", "call":
		return "meeting"
	case "решение", "решили", "decision", "decided":
		return "decision"
	case "жду", "ждем", "ожидаю", "ожидаем", "ожидание", "waiting", "wait":
		return "waiting"
	case "цель", "goal":
		return "goal"
	case "риск", "risk":
		return "risk"
	case "задача", "поручение", "action", "task", "todo", "сделать", "проверить", "подготовить",
		"отправить", "обсудить", "согласовать", "позвонить", "написать", "напомнить", "запланировать",
		"провести", "добавить", "обновить", "исправить", "создать", "передать", "узнать", "review",
		"send", "check", "prepare", "schedule", "remind", "finish", "fix", "update", "write", "create", "add", "discuss":
		return "action"
	default:
		return "inbox"
	}
}

func parseText(body string, now time.Time) *parseInput {
	title, _, _ := strings.Cut(strings.TrimSpace(body), "\n")
	title = strings.TrimSpace(title)
	if runes := []rune(title); len(runes) > 160 {
		title = string(runes[:160])
	}
	prose := proseOnly(body)
	input := &parseInput{parsedEntry: parsedEntry{
		Title: title, Kind: inferKind(prose), People: []parsedCard{}, Warnings: []string{},
	}}
	input.text = normalizeInput(input.readLabels(prose))
	input.readTime(now)
	return input
}

func (p *parseInput) readLabels(prose string) string {
	labels := map[string]string{}
	ambiguous := map[string]bool{}
	var remaining strings.Builder
	cursor := 0
	matches := labelPattern.FindAllStringSubmatchIndex(prose, -1)
	for i, match := range matches {
		remaining.WriteString(prose[cursor:match[0]])
		remaining.WriteByte(' ')
		cursor = match[1]
		key := "project"
		label := strings.ToLower(prose[match[2]:match[3]])
		switch {
		case label == "feature" || strings.HasPrefix(label, "ф"):
			key = "feature"
		case label == "epic" || strings.HasPrefix(label, "э"):
			key = "epic"
		}
		var value string
		if match[4] >= 0 {
			quoted := []rune(prose[match[4]:match[5]])
			value = string(quoted[1 : len(quoted)-1])
		} else {
			end := len(prose)
			if i+1 < len(matches) {
				end = matches[i+1][0]
			}
			value = prose[cursor:end]
			if boundary := labelEnd.FindStringIndex(value); boundary != nil {
				value = value[:boundary[0]]
			}
			cursor += len(value)
		}
		value = strings.TrimSpace(value)
		if value == "" || ambiguous[key] {
			continue
		}
		if labels[key] != "" && normalizeInput(labels[key]) != normalizeInput(value) {
			p.warn("Указано несколько названий для одного поля")
			ambiguous[key] = true
			delete(labels, key)
			continue
		}
		labels[key] = value
	}
	p.Feature, p.Epic = labels["feature"], labels["epic"]
	p.projectName = normalizeInput(strings.TrimPrefix(labels["project"], "#"))
	p.ambiguousProject = ambiguous["project"]
	// Keep explicit metadata out of ordinary name and date matching.
	remaining.WriteString(prose[cursor:])
	return remaining.String()
}
