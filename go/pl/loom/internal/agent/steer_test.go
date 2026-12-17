// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// Authors: liubang (it.liubang@gmail.com)
// Created: 2026/07/26

package agent

import (
	"errors"
	"slices"
	"testing"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
)

func TestSteerCellRecallUsesIdentityAndPreservesOrder(t *testing.T) {
	cell := NewSteerCell()
	first := enqueue(t, cell, "same", false)
	second := enqueue(t, cell, "same", false)
	third := enqueue(t, cell, "third", false)
	if first.ID == second.ID || !cell.Withdraw(second.ID) || cell.Withdraw(second.ID) {
		t.Fatalf("withdrawing the second copy did not address only %v", second.ID)
	}
	if got := cell.TakeSteers(); !slices.Equal(got, []domain.QueuedPrompt{first, third}) {
		t.Fatalf("TakeSteers = %v, want remaining messages in FIFO order", got)
	}
	if cell.Withdraw(first.ID) {
		t.Fatal("a claimed steer cannot be withdrawn")
	}
}

func TestSteerCellPeekIsNonDestructive(t *testing.T) {
	cell := NewSteerCell()
	item := enqueue(t, cell, "note", false)
	pending := cell.Pending()
	if !slices.Equal(pending, []domain.QueuedPrompt{item}) {
		t.Fatalf("Pending = %v", pending)
	}
	pending[0].Text = "tampered"
	if got := cell.Pending(); !slices.Equal(got, []domain.QueuedPrompt{item}) {
		t.Fatalf("Pending shares backing array with the queue: %v", got)
	}
}

func TestSteerCellRejectsBlankAndFull(t *testing.T) {
	cell := NewSteerCell()
	if _, _, err := cell.Enqueue("   ", false); err == nil {
		t.Fatal("blank text should be rejected")
	}
	for range SteerCellCapacity {
		enqueue(t, cell, "prompt", false)
	}
	if _, _, err := cell.Enqueue("overflow", true); !errors.Is(err, ErrSteerCellFull) {
		t.Fatalf("enqueue past shared capacity = %v, want ErrSteerCellFull", err)
	}
}

func TestSteerCellDualQueue(t *testing.T) {
	cell := NewSteerCell()
	first := enqueue(t, cell, "followup-1", true)
	second := enqueue(t, cell, "followup-2", true)
	steer := enqueue(t, cell, "steer", false)
	if got := cell.TakeForNextTurn(); !slices.Equal(got, []domain.QueuedPrompt{steer}) {
		t.Fatalf("leftover steers must precede followups, got %v", got)
	}
	if got := cell.TakeSteers(); len(got) != 0 {
		t.Fatalf("followups were taken for injection: %v", got)
	}
	if got := cell.TakeForNextTurn(); !slices.Equal(got, []domain.QueuedPrompt{first}) {
		t.Fatalf("one followup per turn, FIFO; got %v", got)
	}
	steer = enqueue(t, cell, "another steer", false)
	if got := cell.Clear(); !slices.Equal(got, []domain.QueuedPrompt{steer, second}) {
		t.Fatalf("Clear = %v, want both queues", got)
	}
	if got := cell.TakeForNextTurn(); len(got) != 0 {
		t.Fatalf("relay after Clear = %v", got)
	}
}

func enqueue(t *testing.T, cell *SteerCell, text string, followup bool) domain.QueuedPrompt {
	t.Helper()
	item, _, err := cell.Enqueue(text, followup)
	if err != nil || item.ID.IsZero() {
		t.Fatalf("Enqueue(%q) = %+v, %v", text, item, err)
	}
	return item
}
