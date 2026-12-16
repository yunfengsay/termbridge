import SwiftUI
import UIKit

private extension UIResponder {
  private static weak var tbCapturedFirstResponder: UIResponder?

  static func tbCurrentFirstResponder() -> UIResponder? {
    tbCapturedFirstResponder = nil
    UIApplication.shared.sendAction(
      #selector(tbCaptureFirstResponder),
      to: nil,
      from: nil,
      for: nil
    )
    let found = tbCapturedFirstResponder
    tbCapturedFirstResponder = nil
    return found
  }

  @objc private func tbCaptureFirstResponder() {
    Self.tbCapturedFirstResponder = self
  }
}

enum IMEComposerResponder {
  /// Synchronously commits any active Chinese/third-party IME marked text on the
  /// focused composer before a SwiftUI Send button reads the bound draft.
  @MainActor
  static func commitActiveMarkedText() {
    guard let responder = UIResponder.tbCurrentFirstResponder() else { return }
    if let field = responder as? UITextField, field.markedTextRange != nil {
      field.unmarkText()
      field.sendActions(for: .editingChanged)
    } else if let view = responder as? UITextView, view.markedTextRange != nil {
      view.unmarkText()
      view.delegate?.textViewDidChange?(view)
    }
  }
}

/// Single-line UIKit-backed composer for `TerminalScreen` that flushes UIKit & third-party IME
/// (`WeType`, Sogou, Pinyin) buffers synchronously via `UITextInputDelegate` so submitted text
/// disappears at 0ms with zero keyboard bounce.
struct SingleLineComposerField: UIViewRepresentable {
  @Binding var text: String
  let placeholder: String
  let focusTrigger: Int
  var dismissTrigger: Int = 0
  var textColor: UIColor = UIColor(white: 0.94, alpha: 1.0)
  var placeholderColor: UIColor = UIColor.white.withAlphaComponent(0.45)
  var tintColor: UIColor = UIColor(red: 0.45, green: 0.78, blue: 1.0, alpha: 1.0)
  var keyboardAppearance: UIKeyboardAppearance = .dark
  var onFocusChange: ((Bool) -> Void)? = nil
  let onSubmit: () -> Void
  var onTextChange: ((String, String) -> Void)? = nil

  func makeCoordinator() -> Coordinator {
    Coordinator(parent: self)
  }

  func makeUIView(context: Context) -> UITextField {
    let field = UITextField(frame: .zero)
    field.delegate = context.coordinator
    field.borderStyle = .none
    field.backgroundColor = .clear
    field.font = UIFont.monospacedSystemFont(
      ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize,
      weight: .regular
    )
    field.textColor = textColor
    field.tintColor = tintColor
    field.keyboardAppearance = keyboardAppearance
    field.returnKeyType = .send
    field.enablesReturnKeyAutomatically = false
    field.autocapitalizationType = .none
    field.autocorrectionType = .no
    field.spellCheckingType = .no
    field.smartQuotesType = .no
    field.smartDashesType = .no
    field.smartInsertDeleteType = .no
    field.setContentHuggingPriority(.defaultLow, for: .horizontal)
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    field.setContentHuggingPriority(.required, for: .vertical)
    field.attributedPlaceholder = NSAttributedString(
      string: placeholder,
      attributes: [.foregroundColor: placeholderColor]
    )
    field.addTarget(
      context.coordinator,
      action: #selector(Coordinator.editingChanged(_:)),
      for: .editingChanged
    )
    context.coordinator.lastFocusTrigger = focusTrigger
    context.coordinator.lastDismissTrigger = dismissTrigger
    return field
  }

  func updateUIView(_ field: UITextField, context: Context) {
    context.coordinator.parent = self
    field.textColor = textColor
    field.tintColor = tintColor
    field.attributedPlaceholder = NSAttributedString(
      string: placeholder,
      attributes: [.foregroundColor: placeholderColor]
    )
    if field.keyboardAppearance != keyboardAppearance {
      field.keyboardAppearance = keyboardAppearance
      if field.isFirstResponder {
        field.reloadInputViews()
      }
    }
    let current = field.text ?? ""
    let modelCleared = !context.coordinator.lastReportedText.isEmpty && text.isEmpty

    if text.isEmpty && (modelCleared || (field.markedTextRange == nil && !current.isEmpty)) {
      context.coordinator.forceClear(field)
    } else if field.markedTextRange == nil && current != text {
      field.text = text
      context.coordinator.lastReportedText = text
    }

    if focusTrigger != context.coordinator.lastFocusTrigger {
      context.coordinator.lastFocusTrigger = focusTrigger
      if !field.isFirstResponder {
        DispatchQueue.main.async {
          field.becomeFirstResponder()
        }
      }
    }
    if dismissTrigger != context.coordinator.lastDismissTrigger {
      context.coordinator.lastDismissTrigger = dismissTrigger
      if field.isFirstResponder {
        DispatchQueue.main.async {
          field.resignFirstResponder()
        }
      }
    }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextField, context: Context) -> CGSize? {
    let height = ceil(max(22, uiView.intrinsicContentSize.height))
    let width = proposal.width ?? uiView.intrinsicContentSize.width
    return CGSize(width: max(40, width), height: height)
  }

  final class Coordinator: NSObject, UITextFieldDelegate {
    var parent: SingleLineComposerField
    var lastReportedText = ""
    var lastFocusTrigger = 0
    var lastDismissTrigger = 0
    private var isProgrammaticUpdate = false

    init(parent: SingleLineComposerField) {
      self.parent = parent
      self.lastReportedText = parent.text
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
      parent.onFocusChange?(true)
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
      parent.onFocusChange?(false)
    }

    func forceClear(_ field: UITextField) {
      isProgrammaticUpdate = true
      field.inputDelegate?.textWillChange(field)
      field.unmarkText()
      field.text = ""
      field.inputDelegate?.textDidChange(field)
      lastReportedText = ""
      isProgrammaticUpdate = false

      // Third-party IME extensions (such as WeType) may post one delayed XPC sync tick;
      // enforce empty visual state if the model draft is still empty on the next runloop turn.
      DispatchQueue.main.async { [weak self, weak field] in
        guard let self, let field, self.parent.text.isEmpty else { return }
        if !(field.text ?? "").isEmpty || field.markedTextRange != nil {
          self.isProgrammaticUpdate = true
          field.inputDelegate?.textWillChange(field)
          field.unmarkText()
          field.text = ""
          field.inputDelegate?.textDidChange(field)
          self.lastReportedText = ""
          self.isProgrammaticUpdate = false
        }
      }
    }

    @objc func editingChanged(_ field: UITextField) {
      guard !isProgrammaticUpdate else { return }
      let next = field.text ?? ""
      let previous = lastReportedText
      guard next != previous else { return }
      lastReportedText = next
      parent.text = next
      parent.onTextChange?(previous, next)
      if parent.text.isEmpty && (!(field.text ?? "").isEmpty || field.markedTextRange != nil) {
        forceClear(field)
      }
    }

    func textFieldShouldReturn(_ field: UITextField) -> Bool {
      field.unmarkText()
      let committed = field.text ?? ""
      if committed != parent.text {
        lastReportedText = committed
        parent.text = committed
      }
      parent.onSubmit()
      if parent.text.isEmpty {
        forceClear(field)
      }
      return false
    }
  }
}

/// Multi-line auto-growing UIKit-backed composer for `GlobalConversationView` and `AgentChatScreen`.
/// Guarantees instant visual clear after send on third-party Chinese keyboards (WeType, Sogou, etc.).
struct MultiLineComposerField: UIViewRepresentable {
  @Binding var text: String
  let placeholder: String
  var focusTrigger: Int = 0
  var maxLines: Int = 6
  var autocapitalization: UITextAutocapitalizationType = .sentences
  var autocorrection: UITextAutocorrectionType = .default

  func makeCoordinator() -> Coordinator {
    Coordinator(parent: self)
  }

  func makeUIView(context: Context) -> UITextView {
    let view = PlaceholderTextView()
    view.delegate = context.coordinator
    view.backgroundColor = .clear
    view.font = UIFont.preferredFont(forTextStyle: .body)
    view.textColor = .label
    view.autocapitalizationType = autocapitalization
    view.autocorrectionType = autocorrection
    view.textContainerInset = .zero
    view.textContainer.lineFragmentPadding = 0
    view.isScrollEnabled = false
    view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    view.placeholderLabel.text = placeholder
    view.placeholderLabel.font = view.font
    view.placeholderLabel.isHidden = !text.isEmpty
    context.coordinator.lastFocusTrigger = focusTrigger
    return view
  }

  func updateUIView(_ view: UITextView, context: Context) {
    context.coordinator.parent = self
    let placeholderView = view as? PlaceholderTextView
    placeholderView?.placeholderLabel.text = placeholder

    let current = view.text ?? ""
    let modelCleared = !context.coordinator.lastReportedText.isEmpty && text.isEmpty
    if text.isEmpty && (modelCleared || (view.markedTextRange == nil && !current.isEmpty)) {
      context.coordinator.forceClear(view)
    } else if view.markedTextRange == nil && current != text {
      view.text = text
      context.coordinator.lastReportedText = text
      placeholderView?.placeholderLabel.isHidden = !text.isEmpty
    } else {
      placeholderView?.placeholderLabel.isHidden = !current.isEmpty
    }

    if focusTrigger != context.coordinator.lastFocusTrigger {
      context.coordinator.lastFocusTrigger = focusTrigger
      if !view.isFirstResponder {
        DispatchQueue.main.async {
          view.becomeFirstResponder()
        }
      }
    }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
    let targetWidth = proposal.width ?? uiView.bounds.width
    let width = targetWidth > 1 ? targetWidth : 240
    let lineHeight = uiView.font?.lineHeight ?? 21
    let minHeight = ceil(lineHeight)
    let maxHeight = ceil(lineHeight * CGFloat(maxLines))
    let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
    let clamped = min(maxHeight, max(minHeight, ceil(fitting)))
    uiView.isScrollEnabled = fitting > maxHeight + 1
    return CGSize(width: width, height: clamped)
  }

  final class Coordinator: NSObject, UITextViewDelegate {
    var parent: MultiLineComposerField
    var lastReportedText = ""
    var lastFocusTrigger = 0
    private var isProgrammaticUpdate = false

    init(parent: MultiLineComposerField) {
      self.parent = parent
      self.lastReportedText = parent.text
    }

    func forceClear(_ view: UITextView) {
      isProgrammaticUpdate = true
      view.inputDelegate?.textWillChange(view)
      view.unmarkText()
      view.text = ""
      view.inputDelegate?.textDidChange(view)
      (view as? PlaceholderTextView)?.placeholderLabel.isHidden = false
      lastReportedText = ""
      isProgrammaticUpdate = false

      DispatchQueue.main.async { [weak self, weak view] in
        guard let self, let view, self.parent.text.isEmpty else { return }
        if !(view.text ?? "").isEmpty || view.markedTextRange != nil {
          self.isProgrammaticUpdate = true
          view.inputDelegate?.textWillChange(view)
          view.unmarkText()
          view.text = ""
          view.inputDelegate?.textDidChange(view)
          (view as? PlaceholderTextView)?.placeholderLabel.isHidden = false
          self.lastReportedText = ""
          self.isProgrammaticUpdate = false
        }
      }
    }

    func textViewDidChange(_ textView: UITextView) {
      guard !isProgrammaticUpdate else { return }
      let next = textView.text ?? ""
      lastReportedText = next
      (textView as? PlaceholderTextView)?.placeholderLabel.isHidden = !next.isEmpty
      if parent.text != next {
        parent.text = next
      }
    }
  }
}

private final class PlaceholderTextView: UITextView {
  let placeholderLabel = UILabel()

  override init(frame: CGRect, textContainer: NSTextContainer?) {
    super.init(frame: frame, textContainer: textContainer)
    placeholderLabel.textColor = .placeholderText
    placeholderLabel.numberOfLines = 1
    placeholderLabel.lineBreakMode = .byTruncatingTail
    placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
    addSubview(placeholderLabel)
    NSLayoutConstraint.activate([
      placeholderLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
      placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
      placeholderLabel.topAnchor.constraint(equalTo: topAnchor),
    ])
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
}
