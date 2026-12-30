import { useState } from "react";
import type { WindowProps } from "../App";
import { call } from "../lib/tauriClient";
import { Icon, Tool } from "../components/Icons";
export default function FloatingTodoWindow({ state, run, open }: WindowProps) {
  const [index, setIndex] = useState(0);
  const pending = state.todos.filter((t) => !t.isDone);
  const item = pending[index % pending.length];
  return (
    <div className="glass row pill floating" data-tauri-drag-region>
      <Icon name="todo" />
      <b data-tauri-drag-region>待办 · {pending.length}</b>
      {item ? (
        <>
          <input
            type="checkbox"
            aria-label={"完成 " + item.task}
            checked={false}
            onChange={() =>
              void run(() =>
                call("toggle_todo", {
                  id: item.id,
                  source: item.source,
                  isDone: true,
                })
              )
            }
          />
          <span className="ellipsis" data-tauri-drag-region title={item.task}>
            {item.task}
          </span>
          {pending.length > 1 && (
            <Tool
              name="next"
              title="下一条"
              onClick={() => setIndex(index + 1)}
            />
          )}
        </>
      ) : (
        <span className="grow">全部完成</span>
      )}
      <Tool
        name="close"
        title="关闭待办"
        onClick={() => open("floating-todo")}
      />
    </div>
  );
}
