package searchquery

import (
	"reflect"
	"testing"
)

func TestParse(t *testing.T) {
	for _, tt := range []struct {
		input string
		want  Query
	}{
		{"ёж  team", Query{Text: "ёж  team", Russian: "ёж", English: "team"}},
		{"тип:задача новые\tэкраны -архив", Query{Target: Entry, Kind: "action", Text: "новые экраны", Russian: "новые экраны", Exclude: []string{"архив"}}},
		{"тип:проект trace-193", Query{Target: Project, Text: "trace-193"}},
		{"тип:человек \"директор проекта\" -\"старый отдел\"", Query{Target: Person, Text: "директор проекта", Exclude: []string{"старый отдел"}}},
		{"тип:запись sprint \"план работы\" \"%_\"", Query{Target: Entry, Text: "sprint", English: "sprint", Phrases: []string{"план работы", "%_"}}},
		{"\"-метка\"", Query{Text: "-метка"}},
		{"тип:неизвестный слово", Query{Text: "тип:неизвестный слово"}},
		{"\"незакрытая фраза", Query{Text: "\"незакрытая фраза"}},
		{"%_\\", Query{Text: "%_\\"}},
		{"тип:человек тип:проект слово", Query{}},
		{"тип:проект", Query{Target: Project}},
		{"-архив", Query{Exclude: []string{"архив"}}},
		{"-", Query{Text: "-"}},
	} {
		t.Run(tt.input, func(t *testing.T) {
			got := Parse(tt.input)
			if !reflect.DeepEqual(got, tt.want) {
				t.Fatalf("got %#v, want %#v", got, tt.want)
			}
		})
	}
}

func TestParseGrowth(t *testing.T) {
	const input = "тип:заявка план -отмена"
	if got := Parse(input); got.Target != All || got.Text != "тип:заявка план" {
		t.Fatalf("legacy literal changed: %#v", got)
	}
	if got := ParseWithGrowth(input, true); got.Target != Growth || got.Text != "план" || !reflect.DeepEqual(got.Exclude, []string{"отмена"}) {
		t.Fatalf("growth filter: %#v", got)
	}
	if got := ParseWithGrowth("тип:заявка тип:запись план", true); got.Text != "" {
		t.Fatalf("conflicting filters: %#v", got)
	}
}
