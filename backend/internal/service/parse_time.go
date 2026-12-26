package service

import (
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

var (
	datePattern = regexp.MustCompile(`[0-9]{4}-[0-9]{2}-[0-9]{2}|[0-9]{1,2}\.[0-9]{1,2}(?:\.[0-9]{4})?|послезавтра|завтра|сегодня|tomorrow|today|day after tomorrow|` +
		`[0-9]{1,2} (?:января|февраля|марта|апреля|мая|июня|июля|августа|сентября|октября|ноября|декабря|` + englishMonths + `)(?: [0-9]{4})?|` +
		`(?:` + englishMonths + `) [0-9]{1,2}(?:,? [0-9]{4})?`)
	clockPattern = regexp.MustCompile(`[0-9]{1,2}:[0-9]{2}(?: ?[ap]m)?|[0-9]{1,2} ?[ap]m`)
	months       = map[string]time.Month{
		"января": 1, "февраля": 2, "марта": 3, "апреля": 4, "мая": 5, "июня": 6,
		"июля": 7, "августа": 8, "сентября": 9, "октября": 10, "ноября": 11, "декабря": 12,
		"january": 1, "february": 2, "march": 3, "april": 4, "may": 5, "june": 6,
		"july": 7, "august": 8, "september": 9, "october": 10, "november": 11, "december": 12,
	}
)

const englishMonths = "january|february|march|april|may|june|july|august|september|october|november|december"

func (p *parseInput) readTime(now time.Time) {
	var dates, clocks int
	for _, span := range datePattern.FindAllStringIndex(p.text, -1) {
		start, end := span[0], span[1]
		if !p.timeBoundary(start, end) {
			continue
		}
		date, recognized := readDate(p.text[start:end], now)
		if !recognized {
			continue
		}
		dates++
		p.Date = date
	}
	for _, span := range clockPattern.FindAllStringIndex(p.text, -1) {
		start, end := span[0], span[1]
		if !p.timeBoundary(start, end) {
			continue
		}
		clocks++
		p.Time = readClock(p.text[start:end])
	}
	switch {
	case dates > 1:
		p.Date = ""
		p.warn("Несколько дат")
	case dates == 1 && p.Date == "":
		p.warn("Некорректная дата")
	}
	switch {
	case clocks > 1:
		p.Time = ""
		p.warn("Несколько вариантов времени")
	case clocks == 1 && p.Time == "":
		p.warn("Некорректное время")
	}
	if p.Date == "" || p.Time == "" {
		return
	}
	civil, err := time.Parse("2006-01-02 15:04", p.Date+" "+p.Time)
	if err != nil {
		return
	}
	p.DueAt = resolveCivilTime(civil, now.Location())
	if p.DueAt == "" {
		p.warn("Местное время отсутствует или неоднозначно")
	}
}

func (p *parseInput) timeBoundary(start, end int) bool {
	left, _ := utf8.DecodeLastRuneInString(p.text[:start])
	right, _ := utf8.DecodeRuneInString(p.text[end:])
	// ISO 8601 allows a literal T between date and time.
	if left == 't' && start >= 11 && p.text[start-4] == '-' {
		left = ' '
	}
	if right == 't' && end-start == 10 && p.text[start+4] == '-' {
		right = ' '
	}
	return !wordRune(left) && !wordRune(right) && left != ':' && right != ':'
}

func readDate(value string, now time.Time) (string, bool) {
	switch value {
	case "сегодня", "today":
		return now.Format(time.DateOnly), true
	case "завтра", "tomorrow":
		return now.AddDate(0, 0, 1).Format(time.DateOnly), true
	case "послезавтра", "day after tomorrow":
		return now.AddDate(0, 0, 2).Format(time.DateOnly), true
	}
	if strings.Contains(value, "-") {
		date, err := time.Parse(time.DateOnly, value)
		if err != nil || date.Year() < 1 {
			return "", true
		}
		return value, true
	}
	parts := strings.Fields(strings.ReplaceAll(value, ",", ""))
	var month time.Month
	if strings.Contains(value, ".") {
		parts = strings.Split(value, ".")
		m, _ := strconv.Atoi(parts[1])
		month = time.Month(m)
	} else {
		if months[parts[0]] != 0 {
			parts[0], parts[1] = parts[1], parts[0]
		}
		month = months[parts[1]]
		if month == 0 {
			return "", false
		}
	}
	day, _ := strconv.Atoi(parts[0])
	year := now.Year()
	if len(parts) == 3 {
		year, _ = strconv.Atoi(parts[2])
	}
	date := time.Date(year, month, day, 0, 0, 0, 0, time.UTC)
	if year < 1 || date.Month() != month || date.Day() != day {
		return "", true
	}
	return date.Format(time.DateOnly), true
}

func readClock(value string) string {
	clock, suffix := value, ""
	if strings.HasSuffix(value, "m") {
		clock, suffix = strings.TrimSpace(value[:len(value)-2]), value[len(value)-2:]
	}
	h, m, _ := strings.Cut(clock, ":")
	hour, _ := strconv.Atoi(h)
	minute, _ := strconv.Atoi(m)
	if suffix != "" {
		if hour == 0 || hour > 12 {
			return ""
		}
		hour %= 12
		if suffix == "pm" {
			hour += 12
		}
	}
	if hour > 23 || minute > 59 {
		return ""
	}
	return time.Date(2000, 1, 1, hour, minute, 0, 0, time.UTC).Format("15:04")
}

// Test each offset in the local transition window. A gap yields no instant,
// while a repeated wall clock time yields two distinct instants.
func resolveCivilTime(civil time.Time, zone *time.Location) string {
	var result string
	for at, limit := civil.Add(-36*time.Hour), civil.Add(36*time.Hour); at.Before(limit); {
		local := at.In(zone)
		_, offset := local.Zone()
		candidate := civil.Add(-time.Duration(offset) * time.Second).In(zone)
		if candidate.Format("2006-01-02 15:04") == civil.Format("2006-01-02 15:04") {
			if result != "" || offset%60 != 0 || candidate.UTC().Year() < 1 || candidate.UTC().Year() > 9999 {
				return ""
			}
			result = candidate.Format(time.RFC3339)
		}
		_, until := local.ZoneBounds()
		if until.IsZero() || !until.After(at) {
			break
		}
		at = until
	}
	return result
}
