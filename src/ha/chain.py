import os

from langchain_core.language_models.chat_models import BaseChatModel
from langchain_core.output_parsers import StrOutputParser
from langchain_core.prompts import ChatPromptTemplate
from langchain_core.runnables import Runnable
from langchain_ollama import ChatOllama


def build_chat_model(model: BaseChatModel | None = None) -> BaseChatModel:
    if model is not None:
        return model
    return ChatOllama(
        model=os.getenv("OLLAMA_MODEL", "llama3.2"),
        base_url=os.getenv("OLLAMA_BASE_URL", "http://localhost:11434"),
        temperature=0,
    )


def build_chain(
    model: BaseChatModel | None = None,
) -> Runnable[dict[str, str], str]:
    prompt = ChatPromptTemplate.from_messages(
        [
            ("system", "You are a helpful assistant. Keep your answers concise."),
            ("human", "{question}"),
        ]
    )
    return prompt | build_chat_model(model) | StrOutputParser()
