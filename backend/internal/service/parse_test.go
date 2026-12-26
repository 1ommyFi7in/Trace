package service

import (
	"context"
	"reflect"
	"strings"
	"testing"
	"time"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

func TestParseInvalidParams(t *testing.T) {
	for _, raw := range []string{
		`{}`, `{"body":null,"timeZone":"UTC"}`, `{"body":"x"}`, `{"body":" ","timeZone":"UTC"}`,
		`{"body":"x\u0000","timeZone":"UTC"}`, `{"body":"x","timeZone":"Local"}`,
		`{"body":"x","timeZone":"../UTC"}`, `{"body":"x","timeZone":"Invalid/Zone"}`,
		`{"body":"x","timeZone":"UTC","private":false}`,
		`{"body":"` + strings.Repeat("я", 8193) + `","timeZone":"UTC"}`,
	} {
		params, ok := rpc.Object([]byte(raw))
		if !ok {
			t.Fatal("invalid fixture")
		}
		_, problem, _ := (&Service{}).Handle(context.Background(), rpc.Request{Method: "entries.parse", Params: params})
		if problem == nil || problem.Code != "VALIDATION" {
			t.Fatalf("expected validation, got %v", problem)
		}
	}
}

func TestParseText(t *testing.T) {
	zone, err := time.LoadLocation("Europe/Moscow")
	if err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 12, 31, 23, 15, 0, 0, zone)
	cards := []store.ParseCard{
		{ID: "1", Name: "Алёна Петрова"},
		{ID: "2", Name: "Иван"},
		{ID: "3", Name: "Иван Сидоров"},
		{ID: "4", Name: "Атлас", Project: true, JiraKey: "ATL"},
		{ID: "5", Name: "План", Project: true},
		{ID: "6", Name: "Север", Project: true},
		{ID: "7", Name: "Север Плюс", Project: true},
	}
	for _, tc := range []struct {
		body, kind, project, owner, feature, epic, due string
		people                                         []string
		warn                                           bool
	}{
		{"Встреча с @Аленой завтра в 10:30 по проекту «Атлас», эпик «Релиз», фича «Поиск»", "meeting", "4", "", "Поиск", "Релиз", "2027-01-01T10:30:00+03:00", []string{"1"}, false},
		{"Задача ATL-42, ответственный: @Иван Сидоров и Алёна", "action", "4", "3", "", "", "", []string{"3", "1"}, false},
		{"Жду @Иван", "waiting", "", "", "", "", "", nil, true},
		{"Решили обсудить с Иваном", "decision", "", "", "", "", "", nil, true},
		{"Риск. Фича «Атлас»", "risk", "", "", "Атлас", "", "", nil, false},
		{"Goal: owner: @Алена. Epic: \"План\"", "goal", "", "1", "", "План", "", []string{"1"}, false},
		{"Эпик «Иван», фича «Алёна»", "inbox", "", "", "Алёна", "Иван", "", nil, false},
		{"Проект Неизвестный, обсудить Атлас", "inbox", "", "", "", "", "", nil, true},
		{"Проект «Атлас Мобильный»", "inbox", "", "", "", "", "", nil, true},
		{"Проект ATL-42", "inbox", "4", "", "", "", "", nil, false},
		{"Проект Север Плюс", "inbox", "7", "", "", "", "", nil, false},
		{"Проект #Север Плюс", "inbox", "7", "", "", "", "", nil, false},
		{"Проект Север Плюс, проект Север", "inbox", "", "", "", "", "", nil, true},
		{"Проект Север Плюс в 10:30", "inbox", "7", "", "", "", "", nil, false},
		{"Фича «Поиск, эпик 12 декабря»", "inbox", "", "", "Поиск, эпик 12 декабря", "", "", nil, false},
		{"Эпик Старый кабинет\nФича Быстрый поиск @Алёна", "inbox", "", "", "Быстрый поиск", "Старый кабинет", "", []string{"1"}, false},
		{"Проект Север Новинка", "inbox", "", "", "", "", "", nil, true},
		{"Проект Север Плюс завтра в 10:30", "inbox", "7", "", "", "", "2027-01-01T10:30:00+03:00", nil, false},
		{"Проект Север Плюс, фича Умный поиск эпик Новый кабинет\n@Алёна", "inbox", "7", "", "Умный поиск", "Новый кабинет", "", []string{"1"}, false},
		{"Фича Полный поиск 12 декабря в 13:00", "inbox", "", "", "Полный поиск", "", "2026-12-12T13:00:00+03:00", nil, false},
		{"Epic New Home feature Quick Search tomorrow at 3 pm", "inbox", "", "", "Quick Search", "New Home", "2027-01-01T15:00:00+03:00", nil, false},
		{"Проект Север Плюс ответственный: @Алёна", "inbox", "7", "1", "", "", "", []string{"1"}, false},
		{"#Иван @Атлас", "inbox", "", "", "", "", "", nil, true},
		{"**Задача** #Атлас @Алена 2028-06-10 в 10:30 фича Поиск эпик Портал", "action", "4", "", "Поиск", "Портал", "2028-06-10T10:30:00+03:00", []string{"1"}, false},
		{"Планирование. Иванов и неалена", "inbox", "", "", "", "", "", nil, false},
		{"План и Атлас", "inbox", "", "", "", "", "", nil, true},
		{"@Алена и @Алена", "inbox", "", "", "", "", "", []string{"1"}, false},
		{"Решение: `@Иван завтра в 20:30` https://host/Атлас/Алёна test@Иван.ru\n~~~go\n@Иван\n~~~\n    @Иван", "decision", "", "", "", "", "", nil, false},
		{"Встреча 12 декабря 2026 в 13:00", "meeting", "", "", "", "", "2026-12-12T13:00:00+03:00", nil, false},
	} {
		t.Run(tc.body, func(t *testing.T) {
			input := parseText(tc.body, now)
			for _, card := range cards {
				input.matchCard(card)
			}
			got := input.finish()
			var people []string
			for _, person := range got.People {
				people = append(people, person.ID)
			}
			var project, owner string
			if got.Project != nil {
				project = got.Project.ID
			}
			if got.Owner != nil {
				owner = got.Owner.ID
			}
			if got.Kind != tc.kind || project != tc.project || owner != tc.owner || got.Feature != tc.feature || got.Epic != tc.epic ||
				got.DueAt != tc.due || !reflect.DeepEqual(people, tc.people) || (len(got.Warnings) > 0) != tc.warn || got.People == nil || got.Warnings == nil {
				t.Fatalf("got %+v", got)
			}
		})
	}
}

func TestParseCivilTime(t *testing.T) {
	zone, err := time.LoadLocation("America/New_York")
	if err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 3, 7, 12, 0, 0, 0, zone)
	for _, tc := range []struct {
		input, date, clock, due string
		warn                    bool
	}{
		{"сегодня", "2026-03-07", "", "", false},
		{"в 9:00", "", "09:00", "", false},
		{"послезавтра 10:20", "2026-03-09", "10:20", "2026-03-09T10:20:00-04:00", false},
		{"2026-11-01T01:30", "2026-11-01", "01:30", "", true},
		{"завтра в 02:30", "2026-03-08", "02:30", "", true},
		{"08.03.2026 в 03:30", "2026-03-08", "03:30", "2026-03-08T03:30:00-04:00", false},
		{"March 8, 2026 at 3 pm", "2026-03-08", "15:00", "2026-03-08T15:00:00-04:00", false},
		{"31.02 25:00", "", "", "", true},
		{"завтра и сегодня 9:00", "", "09:00", "", true},
		{"завтра 09:00 или 10:00", "2026-03-08", "", "", true},
	} {
		t.Run(tc.input, func(t *testing.T) {
			got := parseText(tc.input, now).finish()
			if got.Date != tc.date || got.Time != tc.clock || got.DueAt != tc.due || (len(got.Warnings) > 0) != tc.warn {
				t.Fatalf("got %+v", got)
			}
		})
	}
}
