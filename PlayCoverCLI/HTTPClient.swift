import Foundation

enum HTTPClient {
    struct Response {
        let statusCode: Int
        let json: [String: Any]
    }

    static func request(method: String,
                        port: Int,
                        path: String,
                        body: [String: Any]? = nil,
                        timeout: TimeInterval = 5.0) -> Result<Response, Error> {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            return .failure(NSError(domain: "playcover-ctl",
                                    code: -1,
                                    userInfo: [NSLocalizedDescriptionKey: "Invalid URL for port \(port)"]))
        }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)

        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var result: Result<Response, Error> = .failure(
            NSError(domain: "playcover-ctl",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "Request did not complete"])
        )

        let task = session.dataTask(with: req) { data, response, error in
            defer {
                session.finishTasksAndInvalidate()
                sem.signal()
            }
            let nextResult: Result<Response, Error>
            if let error {
                nextResult = .failure(error)
            } else {
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                var json: [String: Any] = [:]
                if let data,
                   !data.isEmpty,
                   let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    json = parsed
                }
                nextResult = .success(Response(statusCode: statusCode, json: json))
            }
            lock.lock()
            result = nextResult
            lock.unlock()
        }
        task.resume()

        if sem.wait(timeout: .now() + timeout + 1.0) == .timedOut {
            task.cancel()
            session.invalidateAndCancel()
            return .failure(
                NSError(domain: "playcover-ctl",
                        code: NSURLErrorTimedOut,
                        userInfo: [NSLocalizedDescriptionKey: "Request timed out after \(timeout)s"])
            )
        }

        lock.lock()
        let finalResult = result
        lock.unlock()
        return finalResult
    }
}
