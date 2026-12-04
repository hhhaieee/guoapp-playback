package core

import (
	"context"
	"net/http"
	"net/http/httptest"
	"reflect"
	"testing"
)

func TestHongguoSuggestionsParsesAndDeduplicates(t *testing.T) {
	body := `{"suggest_list":[
		{"name":"持械入宋：第一季","word_type":"short_play_name"},
		{"name":"持械入宋","word_type":"short_play_name"},
		{"name":"持械入宋：第一季","word_type":"short_play_name"},
		{"name":"  "},
		{"name":"持械入宋：第二季"},
		{"name":"另一部剧"}
	]}`
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("app_id") != hongguoSuggestAppID {
			t.Errorf("app_id = %q", r.URL.Query().Get("app_id"))
		}
		if r.URL.Query().Get("query") != "持械入" {
			t.Errorf("query = %q", r.URL.Query().Get("query"))
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(body))
	}))
	defer server.Close()

	got, err := hongguoSuggestionsAt(context.Background(), server.Client(), server.URL, "  持械入  ")
	if err != nil {
		t.Fatalf("suggestions error: %v", err)
	}
	want := []string{"持械入宋：第一季", "持械入宋", "持械入宋：第二季", "另一部剧"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("suggestions = %#v, want %#v", got, want)
	}
}

func TestHongguoSuggestionsEmptyQuery(t *testing.T) {
	got, err := hongguoSuggestionsAt(context.Background(), http.DefaultClient, "http://127.0.0.1:1", "  ")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if len(got) != 0 {
		t.Fatalf("expected empty, got %#v", got)
	}
}

func TestHongguoSuggestionsInvalidResponse(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte("not json"))
	}))
	defer server.Close()
	if _, err := hongguoSuggestionsAt(context.Background(), server.Client(), server.URL, "abc"); err == nil {
		t.Fatal("expected error for invalid response")
	}
}
