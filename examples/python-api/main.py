"""A small to-do list API with FastAPI, kept in memory.

Railpack starts it with uvicorn on $PORT (8000 by default). Try:

    curl localhost:8000/
    curl -X POST localhost:8000/todos -H 'content-type: application/json' -d '{"title": "try h9x"}'
    curl localhost:8000/todos
    curl -X POST localhost:8000/todos/1/done
"""

import platform

from fastapi import FastAPI, HTTPException
from pydantic import BaseModel

app = FastAPI(title="python-api")


class NewTodo(BaseModel):
    title: str


class Todo(BaseModel):
    id: int
    title: str
    done: bool = False


todos: dict[int, Todo] = {}


@app.get("/")
def hello() -> dict:
    return {
        "message": "Hello from Python FastAPI!",
        "python": platform.python_version(),
        "todos": len(todos),
    }


@app.get("/todos")
def list_todos() -> list[Todo]:
    return list(todos.values())


@app.post("/todos", status_code=201)
def add_todo(new: NewTodo) -> Todo:
    todo = Todo(id=max(todos, default=0) + 1, title=new.title)
    todos[todo.id] = todo
    return todo


@app.post("/todos/{todo_id}/done")
def finish_todo(todo_id: int) -> Todo:
    if todo_id not in todos:
        raise HTTPException(status_code=404, detail="no such todo")
    todos[todo_id].done = True
    return todos[todo_id]


@app.delete("/todos/{todo_id}", status_code=204)
def delete_todo(todo_id: int) -> None:
    if todos.pop(todo_id, None) is None:
        raise HTTPException(status_code=404, detail="no such todo")
