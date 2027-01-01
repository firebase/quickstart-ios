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
import OSLog
import PhotosUI
import SwiftUI
import AVFoundation
import Combine
import ConversationKit

@MainActor
class MultimodalViewModel: ObservableObject {
  @Published var messages = [ChatMessage]()
  @Published var initialPrompt: String = ""
  @Published var title: String = ""
  @Published var error: Error?
  @Published var inProgress = false

  @Published var presentErrorDetails: Bool = false

  @Published var attachments = [MultimodalAttachment]()

  private var model: GenerativeModel
  private var chat: Chat
  private var chatTask: Task<Void, Never>?
  private let logger = Logger(subsystem: "com.example.firebaseai", category: "MultimodalViewModel")

  private var sample: Sample?
  private var backendType: BackendOption
  private var fileDataParts: [FileDataPart]?

  init(backendType: BackendOption, sample: Sample? = nil) {
    self.sample = sample
    self.backendType = backendType

    let firebaseService = backendType == .googleAI
      ? FirebaseAI.firebaseAI(backend: .googleAI())
      : FirebaseAI.firebaseAI(backend: .agentPlatform())

    model = firebaseService.generativeModel(
      modelName: sample?.modelName ?? "gemini-3.5-flash-lite",
      systemInstruction: sample?.systemInstruction
    )

    if let chatHistory = sample?.chatHistory, !chatHistory.isEmpty {
      messages = ChatMessage.from(chatHistory)
      chat = model.startChat(history: chatHistory)
    } else {
      chat = model.startChat()
    }

    initialPrompt = sample?.initialPrompt ?? ""
    title = sample?.title ?? ""

    fileDataParts = sample?.fileDataParts
    if let fileDataParts = fileDataParts, !fileDataParts.isEmpty {
      for fileDataPart in fileDataParts {
        attachments.append(MultimodalAttachment(fileDataPart: fileDataPart))
      }
    }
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
    attachments.removeAll()
    initialPrompt = ""
  }

  func stop() {
    chatTask?.cancel()
    chatTask = nil
    inProgress = false
    error = nil
  }

  private func internalSendMessageStreaming(_ text: String) async {
    chatTask?.cancel()

    chatTask = Task {
      guard !Task.isCancelled else { return }
      inProgress = true
      defer {
        if !Task.isCancelled {
          inProgress = false
        }
      }

      let userMessage = ChatMessage(content: text, participant: .user, attachments: attachments)
      messages.append(userMessage)
      let systemMessage = ChatMessage.pending(participant: .other)
      let responseMessageID = systemMessage.id
      messages.append(systemMessage)
      defer {
        if Task.isCancelled {
          messages.removeAll { $0.id == responseMessageID && $0.pending }
        }
      }

      do {
        var parts: [any PartsRepresentable] = [text]

        if backendType == .agentPlatform, let fileDataParts = fileDataParts,
          !fileDataParts.isEmpty {
          // This is a patch for Cloud Storage support. Only available when using Agent Platform Gemini API.
          // For non-text inputs (e.g., media files), you can attach files from Cloud Storage to the request.
          // if you do not want to use Cloud Storage, you can remove this `if` statement.
          // Reference: https://firebase.google.com/docs/ai-logic/solutions/cloud-storage
          for fileDataPart in fileDataParts {
            parts.append(fileDataPart)
          }
        } else {
          for attachment in attachments {
            guard !Task.isCancelled else { return }
            if let inlineDataPart = await attachment.toInlineDataPart() {
              parts.append(inlineDataPart)
            }
          }
        }

        guard !Task.isCancelled else { return }

        attachments.removeAll()

        let responseStream = try chat.sendMessageStream(parts)
        for try await chunk in responseStream {
          guard !Task.isCancelled,
            let index = messages.firstIndex(where: { $0.id == responseMessageID }) else { return }
          messages[index].pending = false
          if let text = chunk.text {
            messages[index].content = (messages[index].content ?? "") + text
          }
        }
      } catch {
        guard !Task.isCancelled else { return }
        self.error = error
        logger.error("Error sending message: \(error)")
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
      inProgress = true
      defer {
        if !Task.isCancelled {
          inProgress = false
        }
      }
      let userMessage = ChatMessage(content: text, participant: .user, attachments: attachments)
      messages.append(userMessage)

      let systemMessage = ChatMessage.pending(participant: .other)
      let responseMessageID = systemMessage.id
      messages.append(systemMessage)
      defer {
        if Task.isCancelled {
          messages.removeAll { $0.id == responseMessageID && $0.pending }
        }
      }

      do {
        var parts: [any PartsRepresentable] = [text]

        if backendType == .agentPlatform, let fileDataParts = fileDataParts,
          !fileDataParts.isEmpty {
          // This is a patch for Cloud Storage support. Only available when using Agent Platform Gemini API.
          // For non-text inputs (e.g., media files), you can attach files from Cloud Storage to the request.
          // if you do not want to use Cloud Storage, you can remove this `if` statement.
          // Reference: https://firebase.google.com/docs/ai-logic/solutions/cloud-storage
          for fileDataPart in fileDataParts {
            parts.append(fileDataPart)
          }
        } else {
          for attachment in attachments {
            guard !Task.isCancelled else { return }
            if let inlineDataPart = await attachment.toInlineDataPart() {
              parts.append(inlineDataPart)
            }
          }
        }

        guard !Task.isCancelled else { return }

        attachments.removeAll()

        let response = try await chat.sendMessage(parts)

        guard !Task.isCancelled,
          let index = messages.firstIndex(where: { $0.id == responseMessageID }) else { return }

        if let responseText = response.text {
          messages[index].content = responseText
          messages[index].pending = false
        }
      } catch {
        guard !Task.isCancelled else { return }
        self.error = error
        logger.error("Error sending message: \(error)")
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

  func addAttachment(_ attachment: MultimodalAttachment) {
    attachments.append(attachment)
  }

  func removeAttachment(_ attachment: MultimodalAttachment) {
    if attachment.isCloudStorage {
      // Remove corresponding fileDataPart when attachment is deleted.
      fileDataParts?.removeAll { $0.uri == attachment.url?.absoluteString }
    }

    attachments.removeAll { $0.id == attachment.id }
  }
}
