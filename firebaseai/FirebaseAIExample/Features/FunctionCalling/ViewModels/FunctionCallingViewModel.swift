// Copyright 2025 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

#if canImport(FirebaseAILogic)
  import FirebaseAILogic
#else
  import FirebaseAI
#endif
import Foundation
import UIKit
import Combine
import ConversationKit

@MainActor
class FunctionCallingViewModel: ObservableObject {
  /// This array holds both the user's and the system's chat messages
  @Published var messages = [ChatMessage]()

  /// Indicates we're waiting for the model to finish
  @Published var busy = false

  @Published var error: Error?
  var hasError: Bool {
    return error != nil
  }

  @Published var presentErrorDetails: Bool = false

  @Published var initialPrompt: String = ""
  @Published var title: String = ""

  private var model: GenerativeModel
  private var chat: Chat

  private var chatTask: Task<Void, Never>?

  private var sample: Sample?
  private var backendType: BackendOption

  init(backendType: BackendOption, sample: Sample? = nil) {
    self.sample = sample
    self.backendType = backendType

    let firebaseService = backendType == .googleAI
      ? FirebaseAI.firebaseAI(backend: .googleAI())
      : FirebaseAI.firebaseAI(backend: .agentPlatform())

    // create a generative model with sample data
    model = firebaseService.generativeModel(
      modelName: sample?.modelName ?? "gemini-3.5-flash-lite",
      tools: sample?.tools,
      systemInstruction: sample?.systemInstruction
    )

    chat = model.startChat()

    initialPrompt = sample?.initialPrompt ?? ""
    title = sample?.title ?? ""
  }

  func sendMessage(_ text: String, streaming: Bool = true) async {
    error = nil
    if streaming {
      await internalSendMessageStreaming(text)
    } else {
      await internalSendMessage(text)
    }
  }

  func startNewChat() {
    stop()
    error = nil
    chat = model.startChat()
    messages.removeAll()
    initialPrompt = ""
  }

  func stop() {
    chatTask?.cancel()
    chatTask = nil
    busy = false
    error = nil
  }

  private func internalSendMessageStreaming(_ text: String) async {
    chatTask?.cancel()

    chatTask = Task {
      guard !Task.isCancelled else { return }
      busy = true
      defer {
        if !Task.isCancelled {
          busy = false
        }
      }

      // first, add the user's message to the chat
      let userMessage = ChatMessage(content: text, participant: .user)
      messages.append(userMessage)

      // add a pending message while we're waiting for a response from the backend
      let systemMessage = ChatMessage.pending(participant: .other)
      let responseMessageID = systemMessage.id
      messages.append(systemMessage)
      defer {
        if Task.isCancelled {
          messages.removeAll { $0.id == responseMessageID && $0.pending }
        }
      }

      do {
        let responseStream = try chat.sendMessageStream(text)

        var functionCalls = [FunctionCallPart]()

        for try await chunk in responseStream {
          guard !Task.isCancelled,
            let index = messages.firstIndex(where: { $0.id == responseMessageID }) else { return }
          if !chunk.functionCalls.isEmpty {
            functionCalls.append(contentsOf: chunk.functionCalls)
          }
          if let text = chunk.text {
            messages[index].content = (messages[index].content ?? "") + text
            messages[index].pending = false
          }
        }

        guard !Task.isCancelled else { return }

        // On functionCalls, never keep reading the old stream or call the second API inside the first for-loop.
        // Start a NEW stream only after the function response turn is sent.
        if !functionCalls.isEmpty {
          try await handleFunctionCallsStreaming(
            functionCalls,
            responseMessageID: responseMessageID
          )
        }
      } catch {
        guard !Task.isCancelled else { return }
        self.error = error
        print("Error sending message: \(error)")
        let errorMessage = ChatMessage(content: "An error occurred. Please try again.",
                                       participant: .other,
                                       error: error,
                                       pending: false)
        if let index = messages.firstIndex(where: { $0.id == responseMessageID }) {
          messages[index] = errorMessage
        }
      }
    }
  }

  private func internalSendMessage(_ text: String) async {
    chatTask?.cancel()

    chatTask = Task {
      guard !Task.isCancelled else { return }
      busy = true
      defer {
        if !Task.isCancelled {
          busy = false
        }
      }

      // first, add the user's message to the chat
      let userMessage = ChatMessage(content: text, participant: .user)
      messages.append(userMessage)

      // add a pending message while we're waiting for a response from the backend
      let systemMessage = ChatMessage.pending(participant: .other)
      let responseMessageID = systemMessage.id
      messages.append(systemMessage)
      defer {
        if Task.isCancelled {
          messages.removeAll { $0.id == responseMessageID && $0.pending }
        }
      }

      do {
        let response = try await chat.sendMessage(text)

        guard !Task.isCancelled else { return }

        if !response.functionCalls.isEmpty {
          try await handleFunctionCalls(response, responseMessageID: responseMessageID)
        } else {
          if let responseText = response.text,
            let index = messages.firstIndex(where: { $0.id == responseMessageID }) {
            // replace pending message with backend response
            messages[index].content = responseText
            messages[index].pending = false
          }
        }
      } catch {
        guard !Task.isCancelled else { return }
        self.error = error
        print("Error sending message: \(error)")
        let errorMessage = ChatMessage(content: "An error occurred. Please try again.",
                                       participant: .other,
                                       error: error,
                                       pending: false)
        if let index = messages.firstIndex(where: { $0.id == responseMessageID }) {
          messages[index] = errorMessage
        }
      }
    }
  }

  private func handleFunctionCallsStreaming(_ functionCalls: [FunctionCallPart],
                                            responseMessageID: UUID) async throws {
    var functionResponses = [FunctionResponsePart]()

    for functionCall in functionCalls {
      switch functionCall.name {
      case "fetchWeather":
        guard case let .string(city) = functionCall.args["city"],
          case let .string(state) = functionCall.args["state"],
          case let .string(date) = functionCall.args["date"] else {
          throw NSError(
            domain: "FunctionCallingError",
            code: 0,
            userInfo: [
              NSLocalizedDescriptionKey: "Malformed arguments for fetchWeather: \(functionCall.args)",
            ]
          )
        }

        functionResponses.append(
          FunctionResponsePart(
            name: functionCall.name,
            response: WeatherService.fetchWeather(city: city, state: state, date: date)
          )
        )
      default:
        print("Unknown function named \"\(functionCall.name)\".")
      }
    }

    if !functionResponses.isEmpty {
      let finalResponse = try chat
        .sendMessageStream([ModelContent(role: "user", parts: functionResponses)])

      for try await chunk in finalResponse {
        guard !Task.isCancelled,
          let index = messages.firstIndex(where: { $0.id == responseMessageID }) else { return }
        guard let candidate = chunk.candidates.first else {
          throw NSError(
            domain: "FunctionCallingError",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "No candidate in response chunk"]
          )
        }

        for part in candidate.content.parts {
          if let textPart = part as? TextPart {
            messages[index].content = (messages[index].content ?? "") + textPart.text
            messages[index].pending = false
          }
        }
      }
    }
  }

  private func handleFunctionCalls(_ response: GenerateContentResponse,
                                   responseMessageID: UUID) async throws {
    var functionResponses = [FunctionResponsePart]()

    for functionCall in response.functionCalls {
      switch functionCall.name {
      case "fetchWeather":
        guard case let .string(city) = functionCall.args["city"],
          case let .string(state) = functionCall.args["state"],
          case let .string(date) = functionCall.args["date"] else {
          throw NSError(
            domain: "FunctionCallingError",
            code: 0,
            userInfo: [
              NSLocalizedDescriptionKey: "Malformed arguments for fetchWeather: \(functionCall.args)",
            ]
          )
        }

        functionResponses.append(
          FunctionResponsePart(
            name: functionCall.name,
            response: WeatherService.fetchWeather(city: city, state: state, date: date)
          )
        )
      default:
        print("Unknown function named \"\(functionCall.name)\".")
      }
    }

    if !functionResponses.isEmpty {
      let finalResponse = try await chat
        .sendMessage([ModelContent(role: "user", parts: functionResponses)])

      guard !Task.isCancelled,
        let index = messages.firstIndex(where: { $0.id == responseMessageID }) else { return }

      guard let candidate = finalResponse.candidates.first else {
        throw NSError(
          domain: "FunctionCallingError",
          code: 1,
          userInfo: [NSLocalizedDescriptionKey: "No candidate in response"]
        )
      }

      for part in candidate.content.parts {
        if let textPart = part as? TextPart {
          messages[index].content = (messages[index].content ?? "") + textPart.text
          messages[index].pending = false
        }
      }
    }
  }
}
