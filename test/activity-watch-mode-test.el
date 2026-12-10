;;; activity-watch-mode-test.el --- Heartbeat context tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'activity-watch-mode)

(ert-deftest activity-watch-non-file-buffer-context ()
  (with-temp-buffer
    (let* ((default-directory temporary-file-directory)
           (activity-watch-project-name-resolvers '(cwd))
           (activity-watch-data-functions
            (list (lambda () `((channel . ,(buffer-name))))))
           (data (alist-get 'data (activity-watch--create-heartbeat
                                  (current-time)))))
      (should (equal (alist-get 'file data) "unknown"))
      (should (equal (alist-get 'buffer data) (buffer-name)))
      (should (equal (alist-get 'channel data) (buffer-name)))
      (should (equal (alist-get 'cwd data)
                     (expand-file-name default-directory))))))

(ert-deftest activity-watch-selected-buffer-not-background-buffer ()
  (let ((foreground (generate-new-buffer " *aw-foreground*"))
        (background (generate-new-buffer " *aw-background*"))
        sampled)
    (unwind-protect
        (save-window-excursion
          (set-window-buffer (selected-window) foreground)
          (with-current-buffer foreground
            (setq-local activity-watch-mode t))
          (cl-letf (((symbol-function 'frame-focus-state) (lambda (&optional _) t))
                    ((symbol-function 'activity-watch--call)
                     (lambda () (setq sampled (current-buffer)))))
            (with-current-buffer background (activity-watch--save)))
          (should (eq sampled foreground)))
      (kill-buffer foreground)
      (kill-buffer background))))

(ert-deftest activity-watch-does-not-record-unfocused-or-disabled-buffer ()
  (let ((foreground (generate-new-buffer " *aw-ineligible*"))
        sampled)
    (unwind-protect
        (save-window-excursion
          (set-window-buffer (selected-window) foreground)
          (with-current-buffer foreground
            (setq-local activity-watch-mode t))
          (cl-letf (((symbol-function 'activity-watch--call)
                     (lambda () (setq sampled t))))
            (dolist (focus '(nil unknown))
              (cl-letf (((symbol-function 'frame-focus-state)
                         (lambda (&optional _) focus)))
                (activity-watch--save)
                (should-not sampled)))
            (with-current-buffer foreground
              (setq-local activity-watch-mode nil))
            (cl-letf (((symbol-function 'frame-focus-state)
                       (lambda (&optional _) t)))
              (activity-watch--save)
              (should-not sampled))))
      (kill-buffer foreground))))

(ert-deftest activity-watch-project-cache-follows-directory ()
  (let ((root (make-temp-file "aw-projects-" t)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "first" root))
          (make-directory (expand-file-name "second" root))
          (with-temp-buffer
            (let ((activity-watch-project-name-resolvers '(cwd)))
              (setq default-directory (expand-file-name "first/" root))
              (should (equal (activity-watch--get-project) "first"))
              (setq default-directory (expand-file-name "second/" root))
              (should (equal (activity-watch--get-project) "second")))))
      (delete-directory root t))))

(ert-deftest activity-watch-missing-directory-retains-context ()
  (with-temp-buffer
    (let* ((default-directory "/this-aw-test-directory-does-not-exist/")
           (activity-watch-project-name-resolvers '(cwd))
           (data (alist-get 'data (activity-watch--create-heartbeat
                                  (current-time)))))
      (should (equal (alist-get 'cwd data) default-directory))
      (should (equal (alist-get 'project data) "unknown"))
      (should (equal (alist-get 'branch data) "unknown")))))

(ert-deftest activity-watch-buffer-switch-bypasses-heartbeat-throttle ()
  (let ((activity-watch-last-context nil)
        (activity-watch-last-file-path nil)
        (activity-watch-last-heartbeat-time nil)
        (activity-watch-max-heartbeat-per-sec 60)
        (activity-watch-project-name-resolvers nil)
        (count 0))
    (cl-letf (((symbol-function 'activity-watch--create-bucket) #'ignore)
              ((symbol-function 'activity-watch--send-heartbeat)
               (lambda (&rest _) (cl-incf count))))
      (with-temp-buffer (activity-watch--call))
      (with-temp-buffer (activity-watch--call))
      (should (= count 2)))))

(ert-deftest activity-watch-deferred-enable-installs-hooks-in-origin-buffer ()
  (let ((foreground (generate-new-buffer " *aw-deferred*"))
        (background (generate-new-buffer " *aw-other*"))
        (activity-watch-init-started nil)
        (activity-watch-init-finished nil)
        callback arguments)
    (unwind-protect
        (cl-letf (((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest args)
                     (setq callback function arguments args)))
                  ((symbol-function 'activity-watch--start-timer) #'ignore))
          (with-current-buffer foreground
            (setq-local activity-watch-mode t)
            (activity-watch-turn-on t))
          (with-current-buffer background
            (apply callback arguments)
            (should-not (memq #'activity-watch--start-timer pre-command-hook)))
          (with-current-buffer foreground
            (should (memq #'activity-watch--start-timer pre-command-hook))
            (apply callback arguments)
            (should (= 1 (cl-count #'activity-watch--start-timer
                                   pre-command-hook)))))
      (kill-buffer foreground)
      (kill-buffer background))))

(ert-deftest activity-watch-deferred-enable-skips-disabled-or-killed-buffer ()
  (let ((buffer (generate-new-buffer " *aw-cancelled*"))
        initialized)
    (unwind-protect
        (cl-letf (((symbol-function 'activity-watch-turn-on)
                   (lambda (&rest _) (setq initialized t))))
          (activity-watch--turn-on-buffer buffer)
          (should-not initialized)
          (kill-buffer buffer)
          (activity-watch--turn-on-buffer buffer)
          (should-not initialized))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest activity-watch-first-change-inside-call-process ()
  "A first change made by `call-process' must not sample synchronously.
The sample runs Git, and Emacs refuses nested `call-process' calls."
  (let ((buffer (generate-new-buffer " *aw-call-process*"))
        sampled)
    (unwind-protect
        (save-window-excursion
          (set-window-buffer (selected-window) buffer)
          (with-current-buffer buffer
            (setq-local activity-watch-mode t)
            (activity-watch--bind-hooks))
          (cl-letf (((symbol-function 'frame-focus-state) (lambda (&optional _) t))
                    ((symbol-function 'activity-watch--call)
                     (lambda ()
                       (call-process "true")
                       (setq sampled (current-buffer)))))
            (with-current-buffer buffer
              (call-process "echo" nil t nil "output"))
            (should-not sampled)
            (while (and activity-watch-deferred-save-timer
                        (accept-process-output nil 0.01)))
            (should (eq sampled buffer))))
      (activity-watch-turn-off)
      (kill-buffer buffer))))

(provide 'activity-watch-mode-test)
;;; activity-watch-mode-test.el ends here
