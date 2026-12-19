import Foundation

extension ForgeDiscovery {
    static let pullRequestQuery = """
        query($owner: String!, $repo: String!, $upstreamOwner: String!, $upstreamRepo: String!,
              $trackingOwner: String!, $trackingRepo: String!, $branch: String!,
              $includeUpstream: Boolean!, $includeTracking: Boolean!) {
          head: repository(owner: $owner, name: $repo) { ...BranchPullRequests }
          upstream: repository(owner: $upstreamOwner, name: $upstreamRepo)
              @include(if: $includeUpstream) { ...BranchPullRequests }
          tracking: repository(owner: $trackingOwner, name: $trackingRepo)
              @include(if: $includeTracking) { ...BranchPullRequests }
          rateLimit { cost }
        }
        fragment BranchPullRequests on Repository {
          nameWithOwner
          pullRequests(states: [OPEN], headRefName: $branch, first: 20) {
            pageInfo { hasNextPage }
            nodes {
              number url isDraft reviewDecision headRefName
              headRepository { nameWithOwner }
            }
          }
        }
        """

    struct DiscoveryVariables: Encodable {
        let owner: String
        let repo: String
        let upstreamOwner: String
        let upstreamRepo: String
        let trackingOwner: String
        let trackingRepo: String
        let includeUpstream: Bool
        let includeTracking: Bool
        let branch: String
    }

    struct DiscoveryResponse: Decodable {
        struct Repositories: Decodable {
            let head: Repository?
            let upstream: Repository?
            let tracking: Repository?
        }

        struct Repository: Decodable {
            let nameWithOwner: String
            let pullRequests: Connection
        }

        struct Connection: Decodable {
            struct PageInfo: Decodable {
                let hasNextPage: Bool
            }

            let pageInfo: PageInfo
            let nodes: [Pull?]
        }

        struct Pull: Decodable {
            struct HeadRepository: Decodable {
                let nameWithOwner: String
            }

            let number: Int
            let url: String
            let isDraft: Bool
            let reviewDecision: String?
            let headRefName: String
            let headRepository: HeadRepository?
        }

        struct Failure: Decodable {}

        let data: Repositories?
        let errors: [Failure]?
    }

    struct WorkflowResponse: Decodable {
        struct Run: Decodable {
            struct Repository: Decodable {
                let fullName: String

                enum CodingKeys: String, CodingKey {
                    case fullName = "full_name"
                }
            }

            let id: Int
            let status: String
            let conclusion: String?
            let name: String?
            let htmlURL: String
            let headBranch: String?
            let headRepository: Repository?

            enum CodingKeys: String, CodingKey {
                case id, status, conclusion, name
                case htmlURL = "html_url"
                case headBranch = "head_branch"
                case headRepository = "head_repository"
            }
        }

        let workflowRuns: [Run]

        enum CodingKeys: String, CodingKey {
            case workflowRuns = "workflow_runs"
        }
    }
}
