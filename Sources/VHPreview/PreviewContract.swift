/// The preview contract's thumbnail sizes in Swift: the sizes a thumbnail is kept at, whoever renders it (a node for
/// its vaults, this Mac for the vaults it holds).
///
/// This is the Swift mirror of vaulthalla-server's preview contract (`core/include/preview/contract/Thumbnails.hpp`,
/// `vh::preview::contract::kDefaultThumbnailSizes`). Once that contract is a shared C library linked as a binary target
/// (design/lite-node.md, rule 4), its binding replaces this type here, in this one place.
public enum PreviewContract {
    /// The thumbnail sizes a node renders and keeps (`caching.thumbnails.sizes`, 128, 256 and 512 px on the long side
    /// by default; the Files tab asks for these). Another size is rendered on demand for that request alone, and
    /// `/preview/batch` never reports it ready: ask for one of these.
    public static let thumbnailSizes = [128, 256, 512]

    /// The smallest standard size that covers `pixels` on the long side; the largest when none does.
    public static func thumbnailSize(covering pixels: Int) -> Int {
        thumbnailSizes.first { $0 >= pixels } ?? thumbnailSizes[thumbnailSizes.count - 1]
    }
}
